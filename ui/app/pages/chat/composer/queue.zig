//! The open session's pending inputs. Wire ids survive reordering. An action keeps a
//! local key, not an index into a list that another client can change.
const std = @import("std");
const wire = @import("ymir_client").wire;
const queue_order = @import("ymir_client").queue_order;
const titan = @import("titan");
const Images = @import("../../../services/Images.zig");
const ImagePipeline = @import("../../../services/ImagePipeline.zig");
const ImagePreview = @import("../../../layouts/overlays/ImagePreview.zig");
const timeline_layout = @import("../timeline/timeline_layout.zig");
const app_file = @import("../../../app.zig");
const Allocator = std.mem.Allocator;
const Piece = titan.text_wrap.Piece;
const elements = titan.elements;
const div = elements.div;
const Button = titan.components.Button;
const Gap = titan.components.Gap;
const IconButton = titan.components.IconButton;
pub const ROWS_MAX: u32 = 64;
const GROUP_LIMIT = 3;
pub const QUEUE_BUBBLE_LINES: u32 = 6;
pub const QUEUE_MAX_SHARE: f32 = 0.35;
/// The column of a pending steer is not narrower than its header buttons need.
const STEER_COLUMN_POINTS_MIN: f32 = 240;
pub const QUEUE_MAX_MIN: f32 = 160;
pub const QUEUE_THUMB_H: f32 = 96;
pub const QUEUE_IMG_SCOPE: u64 = @as(u64, 1) << 40;
pub const COMPOSER_IMG_SCOPE: u64 = @as(u64, 1) << 41;
pub const STOP_WAIT_MS: u64 = 5000;
pub const Key = enum(u32) { none = 0, _ };
pub const Source = enum { local, remote };
pub const Action = struct {
    source: Source,
    key: Key,
    /// `send` is a choice of the user; `start` is the queue that starts its first prompt.
    kind: enum { remove, send, start, back, edit, cancel_edit, move_up, move_down },
};
pub const Handoff = enum { waiting, offered };
pub const FocusControl = enum { none, send, back, edit, remove, move_up, move_down };
pub const ModeBounds = struct { count: u32, first: bool, last: bool };
pub const WorkingState = struct {
    /// Phase label beside the pulsing pixel dot (e.g. "Working", "Thinking", "Running tools").
    phase: []const u8 = "Working",
    /// Elapsed wall seconds of the active turn.
    elapsed_s: u32 = 0,
    stopping: bool = false,
    retry_wait_s: ?u32 = null,
    retry_attempt: u32 = 0,
    retry_max: u32 = 0,
};

pub const DrawOpts = struct {
    mode_filter: ?wire.TurnMode = null,
    queue_update: bool = false,
    /// When set, draws the Working Row above the Steer & Queue stack (exact Odin placement).
    working: ?WorkingState = null,
};

/// Height of the Working Row above the Steer & Queue stack.
pub fn working_row_height(ctx: *const titan.Context) f32 {
    if (ctx.metrics.unit == .cell) return ctx.metrics.line;
    return ctx.metrics.control_height(.medium);
}

/// Renders the Working Row above the Steer & Queue stack (HTML 469-476):
/// clean pulsing pixel dot (zero braille spinner in pixel mode), phase label, and elapsed time.
pub fn draw_working_row(ctx: *titan.Context, state: WorkingState) titan.context.Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const sem = titan.themes.tokens_of(&ctx.options.theme);
    const row_h = working_row_height(ctx);
    var tree = elements.open(ctx);
    const row = try tree.begin_free(ctx, div().at(@src()).tag("working_row")
        .w(.grow).h(.{ .fixed = row_h }).items_center().gap(.sm)
        .px(if (pixels) .xs else .none));
    defer row.end(ctx);
    if (pixels) {
        // Pulsing 7px accent pixel dot (never a braille spinner in pixel mode).
        const step = titan.animation.step_at(ctx, @src(), 600);
        const dim = if (step) |t| ((t / 600) % 2 == 1) else false;
        var dot_color = sem.accent;
        if (dim) dot_color.a = @intCast(@as(u16, dot_color.a) * 45 / 100);
        const dot_sz = @max(5.0, ctx.metrics.px(7, 0));
        var dot_tree = elements.open(ctx);
        try dot_tree.lower(ctx, div().at(@src()).tag("working_dot")
            .w(.{ .fixed = dot_sz }).h(.{ .fixed = dot_sz })
            .rounded(.pill).bg(.accent).fill_override(dot_color));
        dot_tree.close();
    } else {
        _ = try titan.label(ctx, @src(), "•", .{ .color = .accent_text, .wrap = .none });
    }
    var elapsed_buf: [24]u8 = undefined;
    const mins = state.elapsed_s / 60;
    const secs = state.elapsed_s % 60;
    const elapsed = std.mem.print(&elapsed_buf, "{d}:{d:0>2}", .{ mins, secs }) catch "0:00";
    var label_buf: [128]u8 = undefined;
    const text = if (state.stopping)
        std.mem.print(
            &label_buf,
            "{s} for {s} · Stopping…",
            .{ state.phase, elapsed },
        ) catch state.phase
    else if (state.retry_wait_s) |wait_s|
        std.mem.print(&label_buf, "{s} for {s} · Retrying in {d}s ({d}/{d})", .{
            state.phase, elapsed, wait_s, state.retry_attempt, state.retry_max,
        }) catch state.phase
    else
        std.mem.print(&label_buf, "{s} for {s}", .{ state.phase, elapsed }) catch state.phase;
    _ = try titan.label(ctx, @src(), text, .{
        .tag = "working_label",
        .role = if (pixels) .small else .ui,
        .color = .muted,
        .wrap = .none,
    });
    if (pixels and !state.stopping) {
        try titan.spacer(ctx, @src(), .none);
        _ = try titan.label(ctx, @src(), "Esc to stop", .{
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        });
    }
}
pub const Editor = union(enum) { none, queue: Key, steer: Key };
/// Why the rows wait for the user. `row`: the prompt that failed is still a row. `draft`: its
/// text left the queue, so the next prompt from the draft goes before the rows. `restart`: the
/// rows come from an earlier run of the app.
pub const Pause = enum { none, row, draft, restart };
/// What the queue needs to draw a queued message's images, for one draw call.
pub const Thumbs = struct {
    gpa: Allocator,
    pipeline: *ImagePipeline,
    images_folded: bool,
};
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
    kind: enum { none, send, cancel, clear, gap } = .none,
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

/// The last `turn/start` whose result is unknown. The host answers a second request with its id
/// from the first one, so the same prompt sent again is not accepted two times.
const Sent = struct {
    request: [32]u8,
    /// The hash of the prompt's text and images.
    prompt: u64,
    /// The hash of the id of the last user row before the prompt.
    row: u64,
};

pub const Queue = struct {
    hold: Hold = .{},
    sent: ?Sent = null,
    keys: [ROWS_MAX]Key = undefined,
    ids: [ROWS_MAX]Span = undefined,
    texts: [ROWS_MAX]Span = undefined,
    modes: [ROWS_MAX]wire.TurnMode = undefined,
    image_counts: [ROWS_MAX]u8 = undefined,
    handoffs: [ROWS_MAX]Handoff = @splat(.waiting),
    wire_pos: [ROWS_MAX]u32 = @splat(0),
    focus_seen: bool = false,
    focused_id: [128]u8 = undefined,
    focused_id_len: u8 = 0,
    focused_control: FocusControl = .none,
    refocus_pending: bool = false,
    focus_lost_to_composer: bool = false,
    expanded: [ROWS_MAX]bool = undefined,
    folded: [ROWS_MAX]bool = @splat(false),
    bubble_scroll: [ROWS_MAX]f32 = @splat(0),
    bubble_scroll_rem: [ROWS_MAX]f32 = @splat(0),
    /// The height of each shown row's thumbnails under its bubble, measured at each pixel draw.
    thumb_heights: [ROWS_MAX]f32 = @splat(0),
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
    /// The rows wait for the user, because the host refused or did not confirm the prompt before
    /// them. Only the next send of the user ends it; an open of the session does not.
    paused: Pause = .none,
    floor_seq: i64 = 0,
    all: bool = false,
    width: f32 = -1,
    line: f32 = 0,
    box_scroll: f32 = 0,
    box_scroll_rem: f32 = 0,
    box_seen: u32 = 0,
    box_steers: u32 = 0,
    box_edit: Key = .none,
    /// The box offset when the edit began: the end of the edit puts it back.
    box_edit_scroll: f32 = 0,
    /// Snapshot of steer texts being pulled back (reference app_queue.odin:106).
    pull_spans: [ROWS_MAX]Span = undefined,
    pull_images: [ROWS_MAX]u8 = @splat(0),
    pull_count: u32 = 0,
    pull_edit: ?u32 = null,
    pull_bytes: std.ArrayList(u8) = .empty,

    pub fn deinit(q: *Queue, gpa: Allocator) void {
        q.steered_clear();
        q.steered_bytes.deinit(gpa);
        q.pull_bytes.deinit(gpa);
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
        q.paused = .none;
        q.awaiting_steer = false;
        q.box_scroll = 0;
        q.box_scroll_rem = 0;
        q.box_seen = 0;
        q.box_edit = .none;
        q.box_edit_scroll = 0;
        q.folded = @splat(false);
        q.bubble_scroll = @splat(0);
        q.bubble_scroll_rem = @splat(0);
        q.bytes.clearRetainingCapacity();
        q.pieces.clearRetainingCapacity();
        q.pull_clear();
    }

    /// Clears the temporary snapshot of steers being pulled back.
    /// reference: src/gui/app_queue.odin:106 (pull_clear).
    pub fn pull_clear(q: *Queue) void {
        q.pull_count = 0;
        q.pull_edit = null;
        q.pull_bytes.clearRetainingCapacity();
    }

    /// Snapshots pending steers (and their attachment counts) before a pull request.
    /// reference: src/gui/app_queue.odin:113 (steer_pull).
    pub fn pull_begin(
        q: *Queue,
        gpa: Allocator,
        steers: []const []const u8,
        img_counts: []const u8,
        edit_index: ?u32,
    ) Allocator.Error!void {
        q.pull_clear();
        const n = @min(steers.len, ROWS_MAX);
        for (steers[0..n], 0..) |body, i| {
            const at: u32 = @intCast(q.pull_bytes.items.len);
            try q.pull_bytes.appendSlice(gpa, body);
            q.pull_spans[i] = .{ .at = at, .len = @intCast(body.len) };
            q.pull_images[i] = if (i < img_counts.len) img_counts[i] else 0;
        }
        q.pull_count = @intCast(n);
        q.pull_edit = edit_index;
    }

    pub const PulledResult = struct {
        edit_key: ?Key = null,
        inserted: u32 = 0,
    };

    /// Inserts withdrawn steers into the local queue preserving their attachment counts and
    /// returns the key of the steer selected for editing, if still present.
    /// reference: src/gui/app_queue.odin:127 (steer_pulled).
    pub fn steer_pulled(
        q: *Queue,
        gpa: Allocator,
        withdrawn: []const []const u8,
    ) Error!PulledResult {
        defer q.pull_clear();
        var result: PulledResult = .{};
        for (0..q.pull_count) |i| {
            const sp = q.pull_spans[i];
            const text_body = q.pull_bytes.items[sp.at..][0..sp.len];
            var found = false;
            for (withdrawn) |w| {
                if (std.mem.eql(u8, w, text_body)) {
                    found = true;
                    break;
                }
            }
            if (!found) continue;
            try q.reserve_prompt(gpa, text_body);
            const key = q.push_pulled(text_body);
            if (q.find(key)) |row_idx| {
                q.image_counts[row_idx] = q.pull_images[i];
            }
            if (q.pull_edit != null and q.pull_edit.? == @as(u32, @intCast(i))) {
                result.edit_key = key;
            }
            result.inserted += 1;
        }
        return result;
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
    pub fn take_alt_arrow(ctx: *titan.Context, code: titan.event.KeyCode) bool {
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const k = event.data.key;
            if (k.action != .press or k.code != code or !k.mods.eql(.{ .alt = true })) continue;
            ctx.handle(event, @src());
            ctx.refresh(@src());
            return true;
        }
        return false;
    }

    pub fn id(q: *const Queue, i: u32) []const u8 {
        const s = q.ids[i];
        return q.bytes.items[s.at..][0..s.len];
    }

    pub fn text(q: *const Queue, i: u32) []const u8 {
        const s = q.texts[i];
        return q.bytes.items[s.at..][0..s.len];
    }
    pub fn set_handoff(q: *Queue, i: u32, h: Handoff) void {
        if (i < q.count) q.handoffs[i] = h;
    }

    pub fn steer_count(q: *const Queue) u32 {
        var n: u32 = 0;
        for (0..q.count) |i| {
            if (q.modes[i] == .steer) n += 1;
        }
        return n;
    }

    pub fn queued_count(q: *const Queue) u32 {
        var n: u32 = 0;
        for (0..q.count) |i| {
            if (q.modes[i] == .queue) n += 1;
        }
        return n;
    }

    pub fn mode_bounds(q: *const Queue, index: u32) ModeBounds {
        if (index >= q.count) return .{ .count = 0, .first = true, .last = true };
        const mode = q.modes[index];
        var count: u32 = 0;
        var first_idx: u32 = index;
        var last_idx: u32 = index;
        for (0..q.count) |i| {
            if (q.modes[i] != mode) continue;
            const u: u32 = @intCast(i);
            if (count == 0) first_idx = u;
            last_idx = u;
            count += 1;
        }
        return .{ .count = count, .first = index == first_idx, .last = index == last_idx };
    }

    pub fn focused_id_slice(q: *const Queue) []const u8 {
        return q.focused_id[0..q.focused_id_len];
    }

    pub fn focused_matches(q: *const Queue, entry_id: []const u8) bool {
        return q.focused_id_len > 0 and std.mem.eql(u8, q.focused_id_slice(), entry_id);
    }

    pub fn note_focus(q: *Queue, entry_id: []const u8, control_kind: FocusControl) void {
        if (entry_id.len == 0 or entry_id.len > q.focused_id.len) {
            q.clear_focus();
            return;
        }
        @memcpy(q.focused_id[0..entry_id.len], entry_id);
        q.focused_id_len = @intCast(entry_id.len);
        q.focused_control = control_kind;
        q.focus_lost_to_composer = false;
    }

    pub fn apply_refocus(
        q: *Queue,
        ctx: *titan.Context,
        control_id: titan.Id,
        entry_id: []const u8,
        control_kind: FocusControl,
        disabled: bool,
    ) void {
        if (disabled or !q.refocus_pending) return;
        if (!q.focused_matches(entry_id)) return;
        if (q.focused_control != control_kind and q.focused_control != .none) return;
        ctx.focus = control_id;
        q.focused_control = control_kind;
        q.refocus_pending = false;
    }

    pub fn observe_focus(
        q: *Queue,
        ctx: *const titan.Context,
        control_id: titan.Id,
        entry_id: []const u8,
        control_kind: FocusControl,
        row_has_focus: *bool,
    ) void {
        if (ctx.focus != control_id) return;
        row_has_focus.* = true;
        q.focus_seen = true;
        q.note_focus(entry_id, control_kind);
    }

    /// Returns the id of the entry immediately following `index` in server/wire order, or null
    /// when `index` is last in server/wire order.
    pub fn wire_next_id(q: *const Queue, index: u32) ?[]const u8 {
        if (index >= q.count) return null;
        const pos = q.wire_pos[index];
        var best_idx: ?u32 = null;
        var best_pos: u32 = std.math.maxInt(u32);
        for (0..q.count) |j| {
            const u: u32 = @intCast(j);
            const p = q.wire_pos[u];
            if (p > pos and p < best_pos) {
                best_pos = p;
                best_idx = u;
            }
        }
        return if (best_idx) |bi| q.id(bi) else null;
    }
    pub fn draw_icon_action(
        q: *Queue,
        ctx: *titan.Context,
        src: std.lang.SourceLocation,
        key: titan.id.Key,
        icon: titan.command.Icon,
        entry_id: []const u8,
        focus_kind: FocusControl,
        row_has_focus: *bool,
        options: IconButton.Options,
    ) titan.context.Error!bool {
        const control_id = try ctx.make_id(src, key);
        q.apply_refocus(ctx, control_id, entry_id, focus_kind, options.disabled);
        const hit = try IconButton.draw(ctx, control_id, icon, options);
        if (hit.fired()) {
            ctx.focus = control_id;
            row_has_focus.* = true;
            q.focus_seen = true;
            q.note_focus(entry_id, focus_kind);
        }
        if (!options.disabled and !q.refocus_pending) {
            q.observe_focus(ctx, control_id, entry_id, focus_kind, row_has_focus);
        }
        return hit.fired();
    }

    pub fn draw_button_action(
        q: *Queue,
        ctx: *titan.Context,
        src: std.lang.SourceLocation,
        key: titan.id.Key,
        label: []const u8,
        entry_id: []const u8,
        focus_kind: FocusControl,
        row_has_focus: *bool,
        options: Button.Options,
    ) titan.context.Error!bool {
        const control_id = try ctx.make_id(src, key);
        q.apply_refocus(ctx, control_id, entry_id, focus_kind, options.disabled);
        const hit = try titan.element.interact(ctx, src, control_id, .{
            .tab = if (options.tab) .stop else null,
            .disabled = options.disabled or options.loading,
            .tab_index = options.tab_index,
        });
        var draw_opts = options;
        draw_opts.interaction = hit;
        const fired = try Button.draw(ctx, src, label, draw_opts);
        if (fired) {
            ctx.focus = control_id;
            row_has_focus.* = true;
            q.focus_seen = true;
            q.note_focus(entry_id, focus_kind);
        }
        if (!options.disabled and !q.refocus_pending) {
            q.observe_focus(ctx, control_id, entry_id, focus_kind, row_has_focus);
        }
        return fired;
    }

    fn draw_control_action(
        q: *Queue,
        ctx: *titan.Context,
        src: std.lang.SourceLocation,
        key: titan.id.Key,
        label: []const u8,
        entry_id: []const u8,
        focus_kind: FocusControl,
        row_has_focus: *bool,
        options: struct {
            tag: []const u8,
            icon: titan.command.Icon = .none,
            tip: ?[]const u8 = null,
        },
    ) titan.context.Error!bool {
        const control_id = try ctx.make_id(src, key);
        q.apply_refocus(ctx, control_id, entry_id, focus_kind, false);
        const hit = try titan.element.interact(ctx, src, control_id, .{});
        const fired = try Button.draw(ctx, src, label, .{
            .tag = options.tag,
            .variant = .icon,
            .size = .default,
            .role = .small,
            .icon = options.icon,
            .interaction = hit,
        });
        if (options.tip) |tip| {
            try titan.Tooltip.new(control_id).text(tip).side(.above).show(ctx);
        }
        if (fired) {
            ctx.focus = control_id;
            row_has_focus.* = true;
            q.focus_seen = true;
            q.note_focus(entry_id, focus_kind);
        }
        if (!q.refocus_pending) {
            q.observe_focus(ctx, control_id, entry_id, focus_kind, row_has_focus);
        }
        return fired;
    }

    pub fn clear_focus(q: *Queue) void {
        q.focused_id_len = 0;
        q.focused_control = .none;
        q.refocus_pending = false;
    }

    pub fn take_focus_lost_to_composer(q: *Queue) bool {
        const lost = q.focus_lost_to_composer;
        q.focus_lost_to_composer = false;
        return lost;
    }

    pub fn find_by_id(q: *const Queue, entry_id: []const u8) ?u32 {
        for (0..q.count) |i| {
            const u: u32 = @intCast(i);
            if (std.mem.eql(u8, q.id(u), entry_id)) return u;
        }
        return null;
    }

    fn reconcile_control(
        mode: wire.TurnMode,
        ctrl: FocusControl,
        bounds: ModeBounds,
    ) ?FocusControl {
        return switch (ctrl) {
            .send, .remove => if (mode == .queue) ctrl else null,
            .back => if (mode == .steer) .back else null,
            .move_up => if (bounds.first)
                (if (bounds.count >= 2) .move_down else .none)
            else
                .move_up,
            .move_down => if (bounds.last)
                (if (bounds.count >= 2) .move_up else .none)
            else
                .move_down,
            .edit, .none => ctrl,
        };
    }

    fn reconcile_focus(q: *Queue, prev_index: ?u32) void {
        if (q.focused_id_len == 0) return;
        if (q.find_by_id(q.focused_id_slice())) |idx| {
            const bounds = q.mode_bounds(idx);
            const next_ctrl = reconcile_control(q.modes[idx], q.focused_control, bounds) orelse {
                q.clear_focus();
                q.focus_lost_to_composer = true;
                return;
            };
            q.focused_control = next_ctrl;
            q.refocus_pending = true;
            return;
        }
        if (q.count == 0) {
            q.clear_focus();
            q.focus_lost_to_composer = true;
            return;
        }
        const fallback: u32 = if (prev_index) |pi|
            if (pi < q.count) pi else q.count - 1
        else
            0;
        const fid = q.id(fallback);
        if (fid.len == 0 or fid.len > q.focused_id.len) {
            q.clear_focus();
            q.focus_lost_to_composer = true;
            return;
        }
        const bounds = q.mode_bounds(fallback);
        const next_ctrl = reconcile_control(q.modes[fallback], q.focused_control, bounds) orelse {
            q.clear_focus();
            q.focus_lost_to_composer = true;
            return;
        };
        @memcpy(q.focused_id[0..fid.len], fid);
        q.focused_id_len = @intCast(fid.len);
        q.focused_control = next_ctrl;
        q.refocus_pending = true;
    }

    pub fn load(q: *Queue, gpa: Allocator, rows: []const wire.QueueEntry) Error!void {
        if (rows.len > ROWS_MAX) return error.QueueTooLarge;
        const prev_focus_idx: ?u32 = if (q.focused_id_len > 0)
            q.find_by_id(q.focused_id_slice())
        else
            null;
        var order_buf: [ROWS_MAX]u32 = undefined;
        const ordered = queue_order.delivery_order(rows, order_buf[0..rows.len]);
        var keys: [ROWS_MAX]Key = undefined;
        var handoffs: [ROWS_MAX]Handoff = @splat(.waiting);
        var expanded: [ROWS_MAX]bool = @splat(false);
        var folded: [ROWS_MAX]bool = @splat(false);
        var bscroll: [ROWS_MAX]f32 = @splat(0);
        var brem: [ROWS_MAX]f32 = @splat(0);
        var total: usize = 0;
        var next = q.next;
        for (ordered, 0..) |src_idx, i| {
            const row = rows[src_idx];
            if (row.id.len == 0) return error.InvalidQueue;
            for (ordered[0..i]) |prior_idx| {
                if (std.mem.eql(u8, row.id, rows[prior_idx].id)) return error.InvalidQueue;
            }
            total += row.id.len + row.text.len;
            if (total > wire.MESSAGE_BYTES_MAX) return error.QueueTooLarge;
            handoffs[i] = if (row.handoff) |h| switch (h) {
                .waiting => .waiting,
                .offered, .sent => .offered,
            } else .waiting;
            for (0..q.count) |j| {
                if (!std.mem.eql(u8, q.id(@intCast(j)), row.id)) continue;
                keys[i] = q.keys[j];
                expanded[i] = q.expanded[j];
                folded[i] = q.folded[j];
                bscroll[i] = q.bubble_scroll[j];
                brem[i] = q.bubble_scroll_rem[j];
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
        for (ordered, 0..) |src_idx, i| {
            const row = rows[src_idx];
            q.ids[i] = q.append(row.id);
            q.texts[i] = q.append(row.text);
            q.wire_pos[i] = src_idx;
            q.modes[i] = row.mode;
            q.image_counts[i] = row.image_count;
        }
        q.count = @intCast(rows.len);
        q.next = next;
        q.keys = keys;
        q.handoffs = handoffs;
        q.expanded = expanded;
        q.folded = folded;
        q.bubble_scroll = bscroll;
        q.bubble_scroll_rem = brem;
        q.width = -1;
        if (q.count <= GROUP_LIMIT) q.all = false;
        q.reconcile_focus(prev_focus_idx);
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

    /// The row that goes now without an order of the user, null when none can. `running`: a turn
    /// of the session runs. A steer goes before the other rows: into that turn, or as the next
    /// prompt.
    pub fn next_send(q: *const Queue, running: bool) ?u32 {
        if (q.waits_for_user() or q.needs_snapshot or q.count == 0) return null;
        if (!running and !q.due) return null;
        if (std.mem.findScalar(wire.TurnMode, q.modes[0..q.count], .steer)) |row|
            return @intCast(row);
        return if (running) null else 0;
    }

    /// Holds the rows behind a prompt that failed. With no rows there is nothing to hold.
    pub fn pause(q: *Queue, cause: Pause) void {
        std.debug.assert(cause != .none);
        q.due = false;
        if (q.count == 0) {
            q.paused = .none;
        } else if (q.paused != .draft) q.paused = cause;
    }

    /// True when no row goes before the user sends a prompt or checks an uncertain one.
    pub fn waits_for_user(q: *const Queue) bool {
        return q.paused != .none or q.hold.kind != .none;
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
        q.handoffs[i] = .waiting;
        q.wire_pos[i] = i;
        q.expanded[i] = false;
        q.folded[i] = false;
        q.bubble_scroll[i] = 0;
        q.bubble_scroll_rem[i] = 0;
        q.count += 1;
        q.width = -1;
        return key;
    }

    /// Insert after prior withdrawals and before ordinary follow-ups. Move the byte suffix
    /// and row metadata together, so edits and removals can still use the same spans.
    pub fn push_pulled(q: *Queue, body: []const u8) Key {
        return q.insert(body, q.pulled);
    }

    /// Insert before all rows. A later withdrawal goes after it.
    pub fn push_first(q: *Queue, body: []const u8) Key {
        return q.insert(body, 0);
    }

    fn insert(q: *Queue, body: []const u8, at: u32) Key {
        std.debug.assert(at <= q.pulled);
        const key = q.push(body);
        const last = q.count - 1;
        const size: u32 = @intCast(body.len);
        const start = q.texts[at].at;
        const end = q.texts[last].at;
        @memmove(q.bytes.items[start + size ..], q.bytes.items[start..end]);
        @memcpy(q.bytes.items[start..][0..size], body);
        for (q.texts[at..last]) |*span| span.at += size;
        inline for (.{
            "keys",          "ids",               "texts",        "modes",
            "handoffs",      "wire_pos",          "expanded",     "folded",
            "bubble_scroll", "bubble_scroll_rem", "image_counts",
        }) |field| {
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
        inline for (.{
            "keys",          "ids",               "texts",        "modes",
            "handoffs",      "wire_pos",          "expanded",     "folded",
            "bubble_scroll", "bubble_scroll_rem", "image_counts",
        }) |field| {
            const items = @field(q, field)[0..q.count];
            @memmove(items[i .. q.count - 1], items[i + 1 ..]);
        }
        q.count -= 1;
        if (q.count == 0) q.paused = .none;
        q.width = -1;
    }

    pub fn shown(q: *const Queue) u32 {
        return if (q.count <= GROUP_LIMIT or q.all) q.count else GROUP_LIMIT - 1;
    }

    fn visible_lines(q: *const Queue, i: usize) u32 {
        const n = q.ranges[i].len;
        if (q.expanded[i]) return n;
        if (n > 2 and q.image_counts[i] == 0) return @min(n, QUEUE_BUBBLE_LINES);
        return @min(n, 1);
    }

    pub fn prepare(q: *Queue, gpa: Allocator, ctx: *titan.Context, width: f32) Allocator.Error!u32 {
        if (q.count == 0) return 0;
        if (q.width != width or q.line != ctx.metrics.line) {
            // reference: a0301b53d:src/gui/app_queue.odin:476-477,498 (bubble_x): a bubble is at
            // most 80% of the pane wide, so its text wraps inside that width less 12 * S side pad.
            const padding: f32 = @floatFromInt(ctx.metrics.space(.lg));
            const wrap = if (ctx.metrics.unit == .pixel)
                @max(1, width * 0.8 - 2 * padding)
            else
                width;
            q.width = -1;
            q.pieces.clearRetainingCapacity();
            for (0..q.count) |i| {
                const start: u32 = @intCast(q.pieces.items.len);
                const body = q.text(@intCast(i));
                var lines = std.mem.splitScalar(u8, body, '\n');
                while (lines.next()) |part| {
                    const before = q.pieces.items.len;
                    try titan.text_wrap.wrap_plain(gpa, ctx.measure.?, part, wrap, &q.pieces);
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
        for (0..q.shown()) |i| lines += 1 + q.visible_lines(i);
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
        ctx: *titan.Context,
        src: std.lang.SourceLocation,
        session: []const u8,
        source: Source,
        lines: u32,
        budget: u16,
        gap: f32,
        /// The row the composer edits: it shows that, not its actions.
        editing: Key,
        images: *Images,
        preview: *ImagePreview,
        thumbs: Thumbs,
        max_pixel_height: ?f32,
    ) ImagePreview.DrawError!?Action {
        return q.draw_with(
            ctx,
            src,
            session,
            source,
            lines,
            budget,
            gap,
            editing,
            images,
            preview,
            thumbs,
            max_pixel_height,
            .{},
        );
    }

    pub fn draw_with(
        q: *Queue,
        ctx: *titan.Context,
        src: std.lang.SourceLocation,
        session: []const u8,
        source: Source,
        lines: u32,
        budget: u16,
        gap: f32,
        editing: Key,
        images: *Images,
        preview: *ImagePreview,
        thumbs: Thumbs,
        max_pixel_height: ?f32,
        opts: DrawOpts,
    ) ImagePreview.DrawError!?Action {
        if (budget == 0) {
            if (opts.working) |working| {
                const work_h = working_row_height(ctx);
                if (max_pixel_height == null or max_pixel_height.? >= work_h) {
                    try draw_working_row(ctx, working);
                }
            }
            return null;
        }
        if (ctx.metrics.unit == .pixel and (source == .local or opts.queue_update)) {
            return q.draw_pixel_local(
                ctx,
                src,
                session,
                source,
                editing,
                images,
                preview,
                thumbs,
                max_pixel_height,
                opts,
            );
        }
        if (opts.working) |working| {
            try draw_working_row(ctx, working);
        }
        const window = try titan.scroll.scroll_list_begin(ctx, src, lines, .{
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
                var group_buf: [32]u8 = undefined;
                const title = if (q.all)
                    "Show fewer"
                else
                    std.mem.print(&group_buf, "Show all {d} queued", .{q.count}) catch unreachable;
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
            const count = q.visible_lines(i);
            if (cursor >= window.first) {
                if (gap > 0 and i > 0 and cursor > window.first) {
                    const gap_id = try ctx.make_id(@src(), .{ .number = i });
                    var gap_tree = elements.open(ctx);
                    try gap_tree.lower(ctx, div().with_id(gap_id).h(.{ .fixed = gap }));
                    gap_tree.close();
                }
                const row_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) });
                var row_tree = elements.open(ctx);
                const row = try row_tree.begin_free(ctx, div().with_id(row_id)
                    .h(.{ .fixed = ctx.metrics.line }).w(.grow).gap(.sm).bg(.surface)
                    .overflow_x_hidden());
                const steer = q.modes[i] == .steer;
                const waits = source == .local and q.waits_for_user();
                const state = if (waits) WAITS else if (steer) "Steer" else "Queued";
                _ = try titan.label(ctx, @src(), state, .{
                    .role = .small,
                    .color = .accent_text,
                });
                const image_count = q.image_counts[i];
                if (image_count != 0) {
                    var label_buffer: [16]u8 = undefined;
                    const label = std.mem.print(&label_buffer, "{d} {s}", .{
                        image_count, if (image_count == 1) "image" else "images",
                    }) catch unreachable;
                    _ = try titan.label(ctx, @src(), label, .{
                        .role = .small,
                        .color = .accent_text,
                    });
                }
                const edited = key != .none and key == editing;
                if (edited) _ = try titan.label(ctx, @src(), "Editing in the composer", .{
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
                    if (waits and try draw_control(ctx, @src(), .none, "Send now", .{
                        .tag = "queue_send",
                        .tip = send_tip(q),
                    })) action = .{ .source = source, .key = key, .kind = .send };
                    const tip = steer_edit_tip(source);
                    if (try IconButton.button(ctx, @src(), .pencil, .{
                        .tag = "steer_edit",
                        .accessible_label = tip,
                        .tooltip_text = tip,
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                    })) action = .{ .source = source, .key = key, .kind = .edit };
                    const back_tip = steer_back_tip(source, waits);
                    if (try draw_control(ctx, @src(), .none, "Back to queue", .{
                        .tag = "steer_back",
                        .tip = back_tip,
                    })) action = .{ .source = source, .key = key, .kind = .back };
                } else if (source == .local) {
                    if (try IconButton.button(ctx, @src(), .pencil, .{
                        .tag = "queue_edit",
                        .accessible_label = "Edit",
                        .tooltip_text = "Edit",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                    })) action = .{ .source = source, .key = key, .kind = .edit };
                    if (try draw_control(ctx, @src(), .none, "Send now", .{
                        .tag = "queue_send",
                        .tip = if (waits) send_tip(q) else null,
                    })) action = .{ .source = source, .key = key, .kind = .send };
                }
                if (range.len > 1 and (q.expanded[i] or count < range.len)) {
                    const title = if (q.expanded[i]) "Show less" else "Show more";
                    if (try control(ctx, @src(), title, "queue_expand")) {
                        q.expanded[i] = !q.expanded[i];
                        ctx.refresh(@src());
                    }
                }
                row.end(ctx);
            }
            cursor += 1;
            const start = @min(count, window.first -| cursor);
            const end = @min(count, window.end -| cursor);
            for (start..end) |j| {
                const piece = q.pieces.items[range.at + j];
                const line_id = try ctx.make_id(@src(), .{ .number = range.at + j });
                var line_tree = elements.open(ctx);
                const line_row = try line_tree.begin_free(ctx, div().with_id(line_id)
                    .h(.{ .fixed = ctx.metrics.line }).w(.grow).bg(.surface));
                try preview.draw_queue(ctx, images, q.text(@intCast(i)), piece, .text);
                line_row.end(ctx);
            }
            cursor += count;
        }
        titan.scroll.scroll_list_end(ctx);
        return action;
    }

    /// Number of attachment chips drawn above queued row `i`: `0` when the row has no
    /// separate images or already places an inline image chip/marker in its text.
    /// reference: src/gui/app_queue.odin:488-496 (`queue_bubble_text`)
    fn above_chip_count(q: *const Queue, i: usize, images: *const Images) usize {
        const count = q.image_counts[i];
        if (count == 0) return 0;
        const body = q.text(@intCast(i));
        if (Images.sent_marker(body, 0) != null or images.has_chip(body)) return 0;
        return @min(@as(usize, count), Images.COUNT_MAX);
    }

    pub fn pixel_view_height(
        q: *const Queue,
        ctx: *const titan.Context,
        editing: Key,
        images: *const Images,
        max_height: ?f32,
    ) f32 {
        return q.pixel_view_height_for(ctx, .local, editing, images, max_height);
    }

    pub fn pixel_view_height_for(
        q: *const Queue,
        ctx: *const titan.Context,
        source: Source,
        editing: Key,
        images: *const Images,
        max_height: ?f32,
    ) f32 {
        return q.pixel_view_height_filtered(ctx, source, editing, images, max_height, null);
    }

    pub fn pixel_view_height_filtered(
        q: *const Queue,
        ctx: *const titan.Context,
        source: Source,
        editing: Key,
        images: *const Images,
        max_height: ?f32,
        mode_filter: ?wire.TurnMode,
    ) f32 {
        var match_buf: [ROWS_MAX]u32 = undefined;
        const matching = q.collect_matching(mode_filter, &match_buf);
        if (matching.len == 0) return 0;
        const line_h = ctx.metrics.line;
        const scale = line_h / 20;
        const chip_h = timeline_layout.image_chip_height(ctx);
        const col_h = @max(0, ctx.metrics.size.height - 9 * line_h);
        const raw_cap = @max(QUEUE_MAX_MIN * scale, col_h * QUEUE_MAX_SHARE);
        const cap = if (max_height) |limit| @min(raw_cap, @max(0, limit)) else raw_cap;
        if (cap <= 0) return 0;
        var vis_buf: [ROWS_MAX]u32 = undefined;
        const split = q.shown_split(matching, editing, &vis_buf);
        const content_h = q.pixel_content_height(
            split.visible,
            split.total_queued,
            source,
            line_h,
            scale,
            chip_h,
            images,
        );
        return if (content_h > cap) cap else content_h;
    }

    /// Opens the right-aligned row and the dashed, unfilled bubble in it
    /// (reference: a0301b53d:src/gui/app_queue.odin:476-535); `bubble_close` ends both.
    fn bubble_open(
        ctx: *titan.Context,
        key: Key,
        edited: bool,
        bubble_h: f32,
        width: BubbleWidth,
        scale: f32,
    ) titan.context.Error!Bubble {
        const row_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) + 3 * ROWS_MAX });
        var tree = elements.open(ctx);
        defer tree.close();
        var row = try tree.begin(ctx, div().with_id(row_id).w(.grow)
            .h(.{ .fixed = bubble_h }).justify_end());
        const box_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) + 4 * ROWS_MAX });
        const sized = switch (width) {
            .column => div().w(.grow),
            .text_max => |max_w| div().max_w(max_w),
        };
        const box = try row.begin(ctx, sized.with_id(box_id).tag("queue_bubble").flex_col()
            .h(.{ .fixed = bubble_h }).border(.thin)
            .border_color(if (edited) .accent else .border_focus)
            .border_dash(.{ .on = 4 * scale, .off = 4 * scale }).rounded(.pill).px(.lg).py(.md)
            .overflow_x_hidden());
        return .{ .row = row, .box = box };
    }

    /// A queued bubble has the width of its text, up to a limit. A steer bubble fills the
    /// column that it shares with its header, so both have the same left and right edge.
    const BubbleWidth = union(enum) { column, text_max: f32 };

    /// The row and the bubble box in it, open until `bubble_close`.
    const Bubble = struct { row: elements.Tree, box: elements.Tree };

    fn bubble_close(ctx: *titan.Context, bubble: Bubble) void {
        bubble.box.end(ctx);
        bubble.row.end(ctx);
    }

    /// One text line of bubble `i`; out of view it keeps its width and draws nothing.
    fn draw_bubble_line(
        q: *Queue,
        ctx: *titan.Context,
        images: *Images,
        preview: *ImagePreview,
        i: usize,
        j: usize,
        visible: bool,
        edited: bool,
    ) ImagePreview.DrawError!void {
        const range = q.ranges[i];
        const piece = q.pieces.items[range.at + j];
        const message = q.text(@intCast(i));
        const line_id = try ctx.make_id(@src(), .{ .number = range.at + j });
        var tree = elements.open(ctx);
        const row = try tree.begin_free(ctx, div().with_id(line_id)
            .h(.{ .fixed = ctx.metrics.line })
            .w(line_width(ctx, message[piece.start..piece.end], visible)));
        const color: titan.command.ColorToken = if (edited) .text else .muted;
        if (visible) try preview.draw_queue(ctx, images, message, piece, color);
        row.end(ctx);
    }

    /// A line out of view draws nothing but keeps its text width, so the bubble's width
    /// stays the width of its whole text (reference: src/gui/app_queue.odin:476-478 bubble_x).
    fn line_width(ctx: *titan.Context, line: []const u8, in_view: bool) titan.element.Sizing {
        if (in_view) return .fit;
        return .{ .fixed = ctx.text_size(.ui, line).width };
    }

    fn steer_header_above(q: *const Queue, i: usize, source: Source) bool {
        return q.modes[i] == .steer and !(source == .local and q.waits_for_user());
    }

    fn steer_hdr_line(line_h: f32) f32 {
        return line_h * 1.1;
    }

    fn steer_hdr_gap(line_h: f32) f32 {
        return line_h * 0.1;
    }

    fn steer_bottom_gap(line_h: f32) f32 {
        return line_h * 0.6;
    }

    fn pixel_row_height(
        q: *const Queue,
        i: usize,
        source: Source,
        line_h: f32,
        scale: f32,
        chip_h: f32,
        images: *const Images,
    ) f32 {
        const chips_h: f32 = if (q.above_chip_count(i, images) > 0) chip_h + 6 * scale else 0;
        const steer_above = q.steer_header_above(i, source);
        const header_h: f32 = if (steer_above)
            steer_hdr_line(line_h) + steer_hdr_gap(line_h)
        else
            0;
        const bottom_h: f32 = if (steer_above)
            steer_bottom_gap(line_h)
        else
            4 * scale + 24 * scale + 12 * scale;
        if (q.text(@intCast(i)).len == 0) {
            return header_h + chips_h + q.thumb_heights[i] + bottom_h;
        }
        const n = q.ranges[i].len;
        const long = n > QUEUE_BUBBLE_LINES;
        const fold_h: f32 = if (long) line_h else 0;
        const folded = long and q.folded[i];
        const vis: u32 = if (folded) QUEUE_BUBBLE_LINES else @max(n, 1);
        const bubble_h = @as(f32, @floatFromInt(vis)) * line_h + 16 * scale;
        return header_h + chips_h + fold_h + bubble_h + q.thumb_heights[i] + bottom_h;
    }

    /// The images of row `i` under its bubble: right-aligned rows of in-memory thumbnails
    /// at most `QUEUE_THUMB_H` tall. Returns their height; draws them when `emit`.
    /// reference: src/gui/app_queue.odin:457-466 (`queue_bubble`)
    fn draw_thumbs(
        q: *const Queue,
        ctx: *titan.Context,
        i: usize,
        images: *Images,
        thumbs: Thumbs,
        emit: bool,
    ) ImagePreview.DrawError!f32 {
        const pipeline = thumbs.pipeline;
        if (!pipeline.any_shown(thumbs.images_folded)) return 0;
        const scope = QUEUE_IMG_SCOPE | i;
        const text_all = q.text(@intCast(i));
        var seen: [Images.COUNT_MAX]Images.ImageId = undefined;
        var src_bytes: [Images.COUNT_MAX][24]u8 = undefined;
        var srcs: [Images.COUNT_MAX][]const u8 = undefined;
        var seen_count: usize = 0;
        var count: usize = 0;
        var from: u32 = 0;
        for (0..text_all.len) |_| {
            const chip = images.next_chip(text_all, from) orelse break;
            from = chip.end;
            const image = images.image_id(text_all[chip.start..chip.end]) orelse continue;
            if (std.mem.findScalar(Images.ImageId, seen[0..seen_count], image) != null) continue;
            if (seen_count == seen.len) break;
            seen[seen_count] = image;
            seen_count += 1;
            var hash = images.content_hash(image);
            const src = try pipeline.mem_src(
                thumbs.gpa,
                images.content(image),
                &hash,
                &src_bytes[count],
            );
            if (!pipeline.is_shown(thumbs.images_folded, scope, src)) continue;
            srcs[count] = src;
            count += 1;
        }
        if (count == 0) return 0;
        const room = @max(0, q.width - ctx.metrics.gap(.xl));
        const height = try pipeline.draw_row(
            thumbs.gpa,
            ctx,
            scope,
            srcs[0..count],
            false,
            room,
            QUEUE_THUMB_H,
        );
        if (!emit) return height;
        const thumbs_key = @backingInt(q.keys[i]) + 6 * ROWS_MAX;
        const thumbs_id = try ctx.make_id(@src(), .{ .number = thumbs_key });
        var thumbs_tree = elements.open(ctx);
        const thumbs_box = try thumbs_tree.begin_free(ctx, div().with_id(thumbs_id)
            .tag("queue_thumbs").flex_col().w(.grow).h(.{ .fixed = height }));
        _ = try pipeline.draw_row(
            thumbs.gpa,
            ctx,
            scope,
            srcs[0..count],
            true,
            room,
            QUEUE_THUMB_H,
        );
        thumbs_box.end(ctx);
        return height;
    }

    fn shown_for(q: *const Queue, editing: Key) u32 {
        if (q.count <= GROUP_LIMIT or q.all) return q.count;
        if (editing != .none) {
            if (q.find(editing)) |idx| {
                if (idx >= GROUP_LIMIT - 1) return q.count;
            }
        }
        return GROUP_LIMIT - 1;
    }

    const Split = struct {
        visible: []u32,
        steer_count: u32,
        total_queued: u32,
        shown_queued: u32,
    };

    fn pixel_content_height(
        q: *const Queue,
        indices: []const u32,
        total_queued: u32,
        source: Source,
        line_h: f32,
        scale: f32,
        chip_h: f32,
        images: *const Images,
    ) f32 {
        var h: f32 = 8 * scale;
        for (indices) |idx| {
            h += q.pixel_row_height(idx, source, line_h, scale, chip_h, images);
        }
        if (total_queued > GROUP_LIMIT) h += 24 * scale + 4 * scale;
        return h;
    }

    fn collect_matching(q: *const Queue, mode_filter: ?wire.TurnMode, out: *[ROWS_MAX]u32) []u32 {
        var n: usize = 0;
        for (0..q.count) |i| {
            if (mode_filter) |m| {
                if (q.modes[i] != m) continue;
            }
            out[n] = @intCast(i);
            n += 1;
        }
        return out[0..n];
    }

    /// Steers always show above queued rows; `GROUP_LIMIT` collapses only queued follow-ups.
    fn shown_split(
        q: *const Queue,
        matching: []const u32,
        editing: Key,
        out: *[ROWS_MAX]u32,
    ) Split {
        var n: usize = 0;
        var steers_n: u32 = 0;
        var total_queued: u32 = 0;
        var edit_queued_past = false;
        for (matching) |idx| {
            if (q.modes[idx] == .steer) {
                out[n] = idx;
                n += 1;
                steers_n += 1;
            } else {
                if (editing != .none and q.keys[idx] == editing and
                    total_queued >= GROUP_LIMIT - 1)
                {
                    edit_queued_past = true;
                }
                total_queued += 1;
            }
        }
        const limit: u32 = if (total_queued <= GROUP_LIMIT or q.all or edit_queued_past)
            total_queued
        else
            GROUP_LIMIT - 1;
        var shown_queued: u32 = 0;
        for (matching) |idx| {
            if (q.modes[idx] == .steer) continue;
            if (shown_queued >= limit) break;
            out[n] = idx;
            n += 1;
            shown_queued += 1;
        }
        return .{
            .visible = out[0..n],
            .steer_count = steers_n,
            .total_queued = total_queued,
            .shown_queued = shown_queued,
        };
    }

    /// Draws the queue in pixel mode: pending steers first with their header above each dashed
    /// bubble, then queued rows with their action row below each dashed bubble.
    fn draw_pixel_local(
        q: *Queue,
        ctx: *titan.Context,
        src: std.lang.SourceLocation,
        session: []const u8,
        source: Source,
        editing: Key,
        images: *Images,
        preview: *ImagePreview,
        thumbs: Thumbs,
        max_height: ?f32,
        opts: DrawOpts,
    ) ImagePreview.DrawError!?Action {
        var remaining_max = max_height;
        if (opts.working) |working| {
            const work_h = working_row_height(ctx);
            if (remaining_max) |limit| {
                if (limit < work_h) return null;
                remaining_max = limit - work_h;
            }
            try draw_working_row(ctx, working);
        }
        var match_buf: [ROWS_MAX]u32 = undefined;
        const matching = q.collect_matching(opts.mode_filter, &match_buf);
        if (matching.len == 0) return null;
        const line_h = ctx.metrics.line;
        const scale = line_h / 20;
        const chip_h = timeline_layout.image_chip_height(ctx);
        const col_h = @max(0, ctx.metrics.size.height - 9 * line_h);
        const raw_cap = @max(QUEUE_MAX_MIN * scale, col_h * QUEUE_MAX_SHARE);
        const cap = if (remaining_max) |limit| @min(raw_cap, @max(0, limit)) else raw_cap;
        if (cap <= 0) return null;
        var vis_buf: [ROWS_MAX]u32 = undefined;
        const split = q.shown_split(matching, editing, &vis_buf);
        const visible = split.visible;
        for (visible) |idx| {
            const measured = try q.draw_thumbs(ctx, idx, images, thumbs, false);
            if (measured != q.thumb_heights[idx]) {
                q.thumb_heights[idx] = measured;
                ctx.refresh(@src());
            }
        }
        const content_h = q.pixel_content_height(
            visible,
            split.total_queued,
            source,
            line_h,
            scale,
            chip_h,
            images,
        );
        const scrolls = content_h > cap;
        const view_h = if (scrolls) cap else content_h;
        const max_scroll = @max(0, content_h - view_h);
        if (split.total_queued != q.box_seen or split.steer_count != q.box_steers) {
            if (split.total_queued > q.box_seen) q.box_scroll = max_scroll;
            if (split.steer_count > q.box_steers) q.box_scroll = 0;
            q.box_seen = split.total_queued;
            q.box_steers = split.steer_count;
        }
        // The edited row scrolls into view only while it is edited. The reference moves the
        // offset only when a row comes (src/gui/app_queue.odin:360-365), so the end of the
        // edit puts back the offset of before: the first row's Send now shows again.
        if (editing != q.box_edit) {
            if (q.box_edit == .none) q.box_edit_scroll = q.box_scroll;
            q.box_edit = editing;
            if (editing == .none) {
                q.box_scroll = q.box_edit_scroll;
            } else {
                var top: f32 = 8 * scale;
                for (visible) |idx| {
                    const rh = q.pixel_row_height(idx, source, line_h, scale, chip_h, images);
                    if (q.keys[idx] == editing) {
                        const bottom = top + rh;
                        if (q.box_scroll < bottom - view_h) q.box_scroll = bottom - view_h;
                        if (q.box_scroll > top) q.box_scroll = top;
                        break;
                    }
                    top += rh;
                }
            }
        }
        q.box_scroll = std.math.clamp(q.box_scroll, 0, max_scroll);
        const list_id = try ctx.make_id(src, .{ .text = session });
        var list_tree = elements.open(ctx);
        const list_box = try list_tree.begin_free(ctx, div().with_id(list_id).tag("queue_list")
            .w(.grow).h(.{ .fixed = view_h }).overflow_hidden());
        const clip_id = try ctx.make_id(@src(), .none);
        var clip_tree = elements.open(ctx);
        const clip_box = try clip_tree.begin_free(ctx, div().with_id(clip_id).w(.grow)
            .h(.{ .fixed = view_h }).overflow_hidden().child_offset(0, -q.box_scroll));
        var content_tree = elements.open(ctx);
        // The inset of the timeline column, so a sent and a queued prompt share the right edge.
        const content = try content_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow)
            .h(.{ .fixed = content_h }).pr(.xl));
        try Gap.put_h(ctx, @src(), 8 * scale);
        var action: ?Action = null;
        var y_pos: f32 = 8 * scale;
        for (visible) |idx| {
            const i: usize = idx;
            const key = q.keys[i];
            const steer_above = q.steer_header_above(i, source);
            const bubble_width: BubbleWidth = if (steer_above)
                .column
            else
                .{ .text_max = @max(1, q.width * 0.8) };
            var steer_column: ?SteerColumn = null;
            if (steer_above) {
                const hdr_line = steer_hdr_line(line_h);
                const hdr_h = hdr_line + steer_hdr_gap(line_h);
                const hdr_vis = !scrolls or
                    (y_pos + hdr_line > q.box_scroll + 0.5 and
                        y_pos < q.box_scroll + view_h - 0.5);
                steer_column = try q.steer_column_open(ctx, key, hdr_vis, scale);
                if (hdr_vis) {
                    if (try q.draw_steer_header(
                        ctx,
                        i,
                        key,
                        source,
                        editing,
                        line_h,
                        opts.queue_update,
                    )) |picked| action = picked;
                } else {
                    const hold_id = try ctx.make_id(@src(), .{
                        .number = @backingInt(key) + 8 * ROWS_MAX,
                    });
                    var hold_tree = elements.open(ctx);
                    try hold_tree.lower(ctx, Gap.h(hdr_h).with_id(hold_id));
                    hold_tree.close();
                }
                y_pos += hdr_h;
            }
            const chip_count = q.above_chip_count(i, images);
            if (chip_count > 0) {
                // reference: src/gui/app_queue.odin:488-496: attached images without an inline
                // "[Image #n]" chip draw right-aligned above the bubble with a 6 * scale gap.
                const chips_vis = !scrolls or
                    (y_pos + chip_h > q.box_scroll + 0.5 and
                        y_pos < q.box_scroll + view_h - 0.5);
                const chips_id = try ctx.make_id(@src(), .{
                    .number = @backingInt(key) + 7 * ROWS_MAX,
                });
                var chips_tree = elements.open(ctx);
                const chips = try chips_tree.begin_free(ctx, div().with_id(chips_id).flex_col()
                    .w(.grow).h(.{ .fixed = chip_h + 6 * scale }));
                if (chips_vis) {
                    var srcs: [Images.COUNT_MAX][]const u8 = @splat("");
                    _ = try timeline_layout.draw_image_chips(
                        ctx,
                        srcs[0..chip_count],
                        @max(0, q.width - ctx.metrics.gap(.xl)),
                    );
                }
                chips.end(ctx);
                y_pos += chip_h + 6 * scale;
            }
            const has_text = q.text(@intCast(i)).len > 0;
            if (has_text) {
                const range = q.ranges[i];
                const long = range.len > QUEUE_BUBBLE_LINES;
                const folded = long and q.folded[i];
                if (long) {
                    const fold_seen = !scrolls or
                        (y_pos >= q.box_scroll - 0.5 and
                            y_pos + line_h <= q.box_scroll + view_h + 0.5);
                    const fold_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) });
                    var fold_tree = elements.open(ctx);
                    const fold = try fold_tree.begin_free(ctx, div().with_id(fold_id)
                        .h(.{ .fixed = line_h }).w(.grow).bg(.surface));
                    try titan.spacer(ctx, @src(), .none);
                    if (fold_seen) {
                        const label = if (folded) "Show more" else "Show less";
                        if (try control(ctx, @src(), label, "queue_expand")) {
                            q.folded[i] = !q.folded[i];
                            q.bubble_scroll[i] = 0;
                            q.bubble_scroll_rem[i] = 0;
                            ctx.refresh(@src());
                        }
                    }
                    fold.end(ctx);
                    y_pos += line_h;
                }
                if (folded) {
                    const inner_view = @as(f32, @floatFromInt(QUEUE_BUBBLE_LINES)) * line_h;
                    const inner_content = @as(f32, @floatFromInt(range.len)) * line_h;
                    const inner_max = @max(0, inner_content - inner_view);
                    q.bubble_scroll[i] = std.math.clamp(q.bubble_scroll[i], 0, inner_max);
                    const bubble_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) });
                    if (wheel_scroll(
                        ctx,
                        @src(),
                        bubble_id,
                        &q.bubble_scroll[i],
                        &q.bubble_scroll_rem[i],
                        inner_max,
                    )) ctx.refresh(@src());
                    // reference: src/gui/app_queue.odin:510-534: the folded text scrolls inside the
                    // same right-aligned dashed, unfilled bubble; only its height is capped.
                    const bubble_h = inner_view + 16 * scale;
                    const edited = key != .none and key == editing;
                    const bubble =
                        try bubble_open(ctx, key, edited, bubble_h, bubble_width, scale);
                    var scroll_tree = elements.open(ctx);
                    const scroll_box = try scroll_tree.begin_free(ctx, div().with_id(bubble_id)
                        .tag("queue_bubble_scroll").w(.fit).h(.{ .fixed = inner_view })
                        .overflow_hidden());
                    const bclip_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) });
                    var bclip_tree = elements.open(ctx);
                    const bclip = try bclip_tree.begin_free(ctx, div().with_id(bclip_id)
                        .h(.{ .fixed = inner_view }).overflow_hidden()
                        .child_offset(0, -q.bubble_scroll[i]));
                    var lines_tree = elements.open(ctx);
                    const lines_box = try lines_tree.begin_free(ctx, div().at(@src()).flex_col()
                        .w(.fit).h(.{ .fixed = inner_content }));
                    const inner_top = y_pos + 8 * scale;
                    const outer_vis = !scrolls or
                        (inner_top + inner_view > q.box_scroll + 0.5 and
                            inner_top < q.box_scroll + view_h - 0.5);
                    for (0..range.len) |j| {
                        const line_top = @as(f32, @floatFromInt(j)) * line_h;
                        const inner_vis = outer_vis and
                            line_top + line_h > q.bubble_scroll[i] + 0.5 and
                            line_top < q.bubble_scroll[i] + inner_view - 0.5;
                        try q.draw_bubble_line(ctx, images, preview, i, j, inner_vis, edited);
                    }
                    lines_box.end(ctx);
                    bclip.end(ctx);
                    scroll_box.end(ctx);
                    bubble_close(ctx, bubble);
                    y_pos += bubble_h;
                } else {
                    const count = @max(range.len, 1);
                    const bubble_h = @as(f32, @floatFromInt(count)) * line_h + 16 * scale;
                    // reference: a0301b53d:src/gui/app_queue.odin:481-535 (dashed bubble).
                    const edited = key != .none and key == editing;
                    const bubble =
                        try bubble_open(ctx, key, edited, bubble_h, bubble_width, scale);
                    for (0..range.len) |j| {
                        const line_y = y_pos + 8 * scale + @as(f32, @floatFromInt(j)) * line_h;
                        const line_vis = !scrolls or
                            (line_y + line_h > q.box_scroll + 0.5 and
                                line_y < q.box_scroll + view_h - 0.5);
                        try q.draw_bubble_line(ctx, images, preview, i, j, line_vis, edited);
                    }
                    if (range.len == 0) {
                        const empty_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) });
                        var empty_tree = elements.open(ctx);
                        try empty_tree.lower(ctx, div().with_id(empty_id).h(.{ .fixed = line_h }));
                        empty_tree.close();
                    }
                    bubble_close(ctx, bubble);
                    y_pos += bubble_h;
                }
            }
            if (steer_column) |column| {
                column.box.end(ctx);
                column.row.end(ctx);
            }
            _ = try q.draw_thumbs(ctx, i, images, thumbs, true);
            if (steer_above) {
                const bottom_gap = 12 * scale;
                const gap_id = try ctx.make_id(@src(), .{
                    .number = @backingInt(key) + 5 * ROWS_MAX,
                });
                var gap_tree = elements.open(ctx);
                try gap_tree.lower(ctx, Gap.h(bottom_gap).with_id(gap_id));
                gap_tree.close();
                y_pos += q.thumb_heights[i] + bottom_gap;
            } else {
                const gap_id = try ctx.make_id(@src(), .{
                    .number = @backingInt(key) + 5 * ROWS_MAX,
                });
                var gap_tree = elements.open(ctx);
                try gap_tree.lower(ctx, Gap.h(4 * scale).with_id(gap_id));
                gap_tree.close();
                y_pos += q.thumb_heights[i] + 4 * scale;
                const act_h = 24 * scale + 12 * scale;
                const act_vis = !scrolls or
                    (y_pos + 24 * scale > q.box_scroll + 0.5 and
                        y_pos < q.box_scroll + view_h - 0.5);
                if (act_vis) {
                    if (try q.draw_local_actions(
                        ctx,
                        i,
                        key,
                        source,
                        editing,
                        scale,
                        opts.queue_update,
                    )) |picked| {
                        action = picked;
                    }
                } else {
                    const hold_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) });
                    var hold_tree = elements.open(ctx);
                    try hold_tree.lower(ctx, Gap.h(act_h).with_id(hold_id));
                    hold_tree.close();
                }
                y_pos += act_h;
            }
        }
        if (split.total_queued > GROUP_LIMIT) {
            const grp_h = 24 * scale;
            const grp_vis = !scrolls or
                (y_pos + grp_h > q.box_scroll + 0.5 and
                    y_pos < q.box_scroll + view_h - 0.5);
            var group_buf: [32]u8 = undefined;
            const title = if (split.shown_queued >= split.total_queued)
                "Show fewer"
            else
                std.mem.print(
                    &group_buf,
                    "Show all {d} queued",
                    .{split.total_queued},
                ) catch unreachable;
            var group_tree = elements.open(ctx);
            const group = try group_tree.begin_free(ctx, div().at(@src()).h(.{ .fixed = grp_h })
                .w(.grow).bg(.surface));
            try titan.spacer(ctx, @src(), .none);
            if (grp_vis) {
                if (try control(ctx, @src(), title, "queue_group")) {
                    q.all = split.shown_queued < split.total_queued;
                    if (q.all) q.box_scroll = std.math.floatMax(f32);
                    ctx.refresh(@src());
                }
            }
            group.end(ctx);
        }
        content.end(ctx);
        clip_box.end(ctx);
        list_box.end(ctx);
        if (scrolls and wheel_scroll(
            ctx,
            src,
            list_id,
            &q.box_scroll,
            &q.box_scroll_rem,
            max_scroll,
        )) ctx.refresh(src);
        return action;
    }

    /// The row and the column of a pending steer in it, open until the end of its bubble.
    const SteerColumn = struct { row: elements.Tree, box: elements.Tree };

    /// Opens the right-aligned column of a pending steer: its header and its bubble fill it, so
    /// their edges are the same. With the header out of view it keeps its last width.
    fn steer_column_open(
        q: *const Queue,
        ctx: *titan.Context,
        key: Key,
        header_shown: bool,
        scale: f32,
    ) titan.context.Error!SteerColumn {
        const width_max = @max(1, q.width - ctx.metrics.gap(.xl));
        const row_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) });
        const box_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) });
        var width_min = STEER_COLUMN_POINTS_MIN * scale;
        if (!header_shown) {
            if (ctx.box_of(box_id)) |last| width_min = @max(width_min, last.width);
        }
        var tree = elements.open(ctx);
        defer tree.close();
        var row = try tree.begin(ctx, div().with_id(row_id).w(.grow).justify_end());
        const box = try row.begin(ctx, div().with_id(box_id).tag("steer_column").flex_col()
            .min_w(@min(width_min, width_max)).max_w(width_max));
        return .{ .row = row, .box = box };
    }

    /// Draws the header row above a pending steer's dashed bubble: Back to queue
    /// aligned over the left edge, and optional move + Edit + Steer on the right.
    fn draw_steer_header(
        q: *Queue,
        ctx: *titan.Context,
        i: usize,
        key: Key,
        source: Source,
        editing: Key,
        line_h: f32,
        queue_update: bool,
    ) titan.context.Error!?Action {
        var action: ?Action = null;
        var row_has_focus = false;
        const idx_u32: u32 = @intCast(i);
        const entry_id = q.id(idx_u32);
        const edited = key != .none and key == editing;
        const bounds = q.mode_bounds(idx_u32);
        const show_move = queue_update and bounds.count >= 2 and !edited;
        const raw_key = @backingInt(key);
        const num_key: titan.id.Key = .{ .number = raw_key };
        const hdr_h = steer_hdr_line(line_h);

        const outer_id = try ctx.make_id(@src(), .{ .number = raw_key + 9 * ROWS_MAX });
        var outer_tree = elements.open(ctx);
        const outer = try outer_tree.begin_free(ctx, div().with_id(outer_id)
            .w(.grow).h(.{ .fixed = hdr_h }).justify_end().items_center().bg(.surface));

        const inner_id = try ctx.make_id(@src(), .{ .number = raw_key + 10 * ROWS_MAX });
        var inner_tree = elements.open(ctx);
        const inner = try inner_tree.begin_free(ctx, div().with_id(inner_id).tag("steer_header")
            .w(.grow).h(.{ .fixed = hdr_h })
            .items_center().gap(.sm));

        if (edited) {
            try titan.spacer(ctx, @src(), .none);
            _ = try titan.label(ctx, @src(), "Editing in the composer", .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            if (try control(ctx, @src(), "Cancel", "queue_cancel_edit"))
                action = .{ .source = source, .key = key, .kind = .cancel_edit };
        } else {
            const back_tip = steer_back_tip(source, false);
            if (try q.draw_control_action(
                ctx,
                @src(),
                num_key,
                "Back to queue",
                entry_id,
                .back,
                &row_has_focus,
                .{ .tag = "steer_back", .icon = .arrow_down, .tip = back_tip },
            )) action = .{ .source = source, .key = key, .kind = .back };
            try titan.spacer(ctx, @src(), .none);

            const right_id = try ctx.make_id(@src(), .{ .number = raw_key + 11 * ROWS_MAX });
            var right_tree = elements.open(ctx);
            const right = try right_tree.begin_free(ctx, div().with_id(right_id)
                .items_center().gap(.xs));
            if (show_move) {
                if (try q.draw_icon_action(
                    ctx,
                    @src(),
                    num_key,
                    .chevron_up,
                    entry_id,
                    .move_up,
                    &row_has_focus,
                    .{
                        .tag = "queue_move_up",
                        .accessible_label = "Move up",
                        .tooltip_text = "Move up",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                        .disabled = bounds.first,
                    },
                )) action = .{ .source = source, .key = key, .kind = .move_up };
                if (try q.draw_icon_action(
                    ctx,
                    @src(),
                    num_key,
                    .chevron_down,
                    entry_id,
                    .move_down,
                    &row_has_focus,
                    .{
                        .tag = "queue_move_down",
                        .accessible_label = "Move down",
                        .tooltip_text = "Move down",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                        .disabled = bounds.last,
                    },
                )) action = .{ .source = source, .key = key, .kind = .move_down };
            }
            const tip = steer_edit_tip(source);
            if (try q.draw_icon_action(
                ctx,
                @src(),
                num_key,
                .pencil,
                entry_id,
                .edit,
                &row_has_focus,
                .{
                    .tag = "steer_edit",
                    .accessible_label = tip,
                    .tooltip_text = tip,
                    .tooltip_options = .{ .side = .above },
                    .icon_size = .small,
                },
            )) action = .{ .source = source, .key = key, .kind = .edit };

            const sem = titan.themes.tokens_of(&ctx.options.theme);
            const tag_id = try ctx.make_id(@src(), .{ .number = raw_key + 12 * ROWS_MAX });
            var tag_tree = elements.open(ctx);
            try tag_tree.lower(ctx, div().with_id(tag_id).tag("steer_tag")
                .px(.xs).gap(.xs).items_center().rounded(.group)
                .bg(.surface).fill_override(sem.badge_accent_bg)
                .border(.thin).border_color(.accent)
                .border_override(sem.badge_accent_border).overlay_border()
                .child(elements.text(titan.command.Icon.corner_down_right.glyph())
                    .icon(.corner_down_right).icon_size(.small).text_role(.small)
                    .text_color(.accent_text).whitespace_nowrap())
                .child(elements.text("Steer").text_role(.small)
                .text_color(.accent_text).whitespace_nowrap()));
            tag_tree.close();
            try titan.Tooltip.new(tag_id)
                .text("Will be read after the current tool finishes")
                .side(.above)
                .show(ctx);
            right.end(ctx);
        }

        if (action == null and show_move and row_has_focus) {
            if (take_alt_arrow(ctx, .up)) {
                if (!bounds.first) action = .{ .source = source, .key = key, .kind = .move_up };
            } else if (take_alt_arrow(ctx, .down)) {
                if (!bounds.last) action = .{ .source = source, .key = key, .kind = .move_down };
            }
        }

        inner.end(ctx);
        outer.end(ctx);
        const gap_id = try ctx.make_id(@src(), .{ .number = raw_key + 13 * ROWS_MAX });
        var gap_tree = elements.open(ctx);
        defer gap_tree.close();
        try gap_tree.lower(ctx, Gap.h(steer_hdr_gap(line_h)).with_id(gap_id));
        return action;
    }

    fn draw_local_actions(
        q: *Queue,
        ctx: *titan.Context,
        i: usize,
        key: Key,
        source: Source,
        editing: Key,
        scale: f32,
        queue_update: bool,
    ) titan.context.Error!?Action {
        var action: ?Action = null;
        var row_has_focus = false;
        const row_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) });
        var row_tree = elements.open(ctx);
        // reference: a0301b53d:src/gui/app_queue.odin:411-436 (24*S row, 2*S gap, Send now with
        // Arrow_Up, Pencil, X).
        const row = try row_tree.begin_free(ctx, div().with_id(row_id).h(.{ .fixed = 24 * scale })
            .w(.grow).gap(.sm).items_center().bg(.surface).overflow_x_hidden());
        try titan.spacer(ctx, @src(), .none);
        const idx_u32: u32 = @intCast(i);
        const entry_id = q.id(idx_u32);
        const steer = q.modes[i] == .steer;
        const waits = source == .local and q.waits_for_user();
        const edited = key != .none and key == editing;
        const bounds = q.mode_bounds(idx_u32);
        const show_move = queue_update and bounds.count >= 2 and !edited;
        const num_key: titan.id.Key = .{ .number = @backingInt(key) };
        if (waits and !edited)
            _ = try titan.label(ctx, @src(), WAITS, .{ .role = .small, .color = .accent_text });
        if (edited) {
            _ = try titan.label(ctx, @src(), "Editing in the composer", .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            if (try control(ctx, @src(), "Cancel", "queue_cancel_edit"))
                action = .{ .source = source, .key = key, .kind = .cancel_edit };
        } else if (steer) {
            if (show_move) {
                if (try q.draw_icon_action(
                    ctx,
                    @src(),
                    num_key,
                    .chevron_up,
                    entry_id,
                    .move_up,
                    &row_has_focus,
                    .{
                        .tag = "queue_move_up",
                        .accessible_label = "Move up",
                        .tooltip_text = "Move up",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                        .disabled = bounds.first,
                    },
                )) action = .{ .source = source, .key = key, .kind = .move_up };
                if (try q.draw_icon_action(
                    ctx,
                    @src(),
                    num_key,
                    .chevron_down,
                    entry_id,
                    .move_down,
                    &row_has_focus,
                    .{
                        .tag = "queue_move_down",
                        .accessible_label = "Move down",
                        .tooltip_text = "Move down",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                        .disabled = bounds.last,
                    },
                )) action = .{ .source = source, .key = key, .kind = .move_down };
            }
            if (waits) {
                if (try q.draw_control_action(
                    ctx,
                    @src(),
                    num_key,
                    "Send now",
                    entry_id,
                    .send,
                    &row_has_focus,
                    .{ .tag = "queue_send", .icon = .arrow_up, .tip = send_tip(q) },
                )) action = .{ .source = source, .key = key, .kind = .send };
            }
            const back_tip = steer_back_tip(source, waits);
            if (try q.draw_control_action(
                ctx,
                @src(),
                num_key,
                "Back to queue",
                entry_id,
                .back,
                &row_has_focus,
                .{ .tag = "steer_back", .icon = .arrow_down, .tip = back_tip },
            )) action = .{ .source = source, .key = key, .kind = .back };
            const tip = steer_edit_tip(source);
            if (try q.draw_icon_action(
                ctx,
                @src(),
                num_key,
                .pencil,
                entry_id,
                .edit,
                &row_has_focus,
                .{
                    .tag = "steer_edit",
                    .accessible_label = tip,
                    .tooltip_text = tip,
                    .tooltip_options = .{ .side = .above },
                    .icon_size = .small,
                },
            )) action = .{ .source = source, .key = key, .kind = .edit };
            if (!waits) _ = try titan.label(ctx, @src(), "Steer", .{
                .role = .small,
                .color = .accent_text,
            });
        } else {
            const sem = titan.themes.tokens_of(&ctx.options.theme);
            var qtag_tree = elements.open(ctx);
            try qtag_tree.lower(ctx, div().at(@src()).key(@backingInt(key)).tag("queued_tag")
                .px(.xs).items_center().rounded(.group)
                .bg(.surface).fill_override(sem.badge_neutral_bg)
                .border(.thin).border_color(.border)
                .border_override(sem.badge_neutral_border).overlay_border()
                .child(elements.text("Queued").text_role(.small)
                .text_color(.muted).whitespace_nowrap()));
            qtag_tree.close();
            if (show_move) {
                if (try q.draw_icon_action(
                    ctx,
                    @src(),
                    num_key,
                    .chevron_up,
                    entry_id,
                    .move_up,
                    &row_has_focus,
                    .{
                        .tag = "queue_move_up",
                        .accessible_label = "Move up",
                        .tooltip_text = "Move up",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                        .disabled = bounds.first,
                    },
                )) action = .{ .source = source, .key = key, .kind = .move_up };
                if (try q.draw_icon_action(
                    ctx,
                    @src(),
                    num_key,
                    .chevron_down,
                    entry_id,
                    .move_down,
                    &row_has_focus,
                    .{
                        .tag = "queue_move_down",
                        .accessible_label = "Move down",
                        .tooltip_text = "Move down",
                        .tooltip_options = .{ .side = .above },
                        .icon_size = .small,
                        .disabled = bounds.last,
                    },
                )) action = .{ .source = source, .key = key, .kind = .move_down };
            }
            if (try q.draw_control_action(
                ctx,
                @src(),
                num_key,
                "Send now",
                entry_id,
                .send,
                &row_has_focus,
                .{ .tag = "queue_send", .icon = .arrow_up, .tip = send_tip(q) },
            )) action = .{ .source = source, .key = key, .kind = .send };
            if (try q.draw_icon_action(
                ctx,
                @src(),
                num_key,
                .pencil,
                entry_id,
                .edit,
                &row_has_focus,
                .{
                    .tag = "queue_edit",
                    .accessible_label = "Edit",
                    .tooltip_text = "Edit",
                    .tooltip_options = .{ .side = .above },
                    .icon_size = .small,
                },
            )) action = .{ .source = source, .key = key, .kind = .edit };
            if (try q.draw_icon_action(
                ctx,
                @src(),
                num_key,
                .close,
                entry_id,
                .remove,
                &row_has_focus,
                .{
                    .tag = "queue_remove",
                    .accessible_label = "Remove",
                    .tooltip_text = "Remove",
                    .tooltip_options = .{ .side = .above },
                    .icon_size = .small,
                },
            )) action = .{ .source = source, .key = key, .kind = .remove };
        }
        if (action == null and show_move and row_has_focus) {
            if (take_alt_arrow(ctx, .up)) {
                if (!bounds.first) action = .{ .source = source, .key = key, .kind = .move_up };
            } else if (take_alt_arrow(ctx, .down)) {
                if (!bounds.last) action = .{ .source = source, .key = key, .kind = .move_down };
            }
        }
        row.end(ctx);
        const gap_id = try ctx.make_id(@src(), .{ .number = @backingInt(key) + ROWS_MAX });
        var gap_tree = elements.open(ctx);
        defer gap_tree.close();
        try gap_tree.lower(ctx, Gap.h(12 * scale).with_id(gap_id));
        return action;
    }
};

const WAITS = "Waits for you";

/// Send now cannot go while an unconfirmed action is not checked.
fn send_tip(q: *const Queue) []const u8 {
    if (q.hold.kind != .none) return "Waits for the unconfirmed text below: check that first";
    return switch (q.paused) {
        .none => "Send now",
        .row, .draft => "A prompt did not go, so the rows wait. Sends this one now",
        .restart => "The app closed before these went, so the rows wait. Sends this one now",
    };
}

/// A local steer never went to the agent; a remote one is taken back from it.
fn steer_edit_tip(source: Source) []const u8 {
    return switch (source) {
        .local => "Edit: the agent does not have it yet; saving sends it",
        .remote => "Edit: takes it back from the agent; saving steers it again",
    };
}

fn steer_back_tip(source: Source, waits: bool) []const u8 {
    return switch (source) {
        .local => if (waits)
            "Makes it a queued prompt: it still waits for you"
        else
            "The agent does not have it yet: it waits in the queue for the run to end",
        .remote => "Takes it back from the agent: it waits in the queue for the run to end",
    };
}

fn wheel_scroll(
    ctx: *titan.Context,
    src: std.lang.SourceLocation,
    id: titan.Id,
    offset: *f32,
    remainder: *f32,
    limit: f32,
) bool {
    if (limit <= 0) return false;
    const target = ctx.target_of(id) orelse return false;
    const events = ctx.frame_events();
    std.debug.assert(events.len <= ctx.options.events_max);
    var moved = false;
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .wheel => |wheel| {
                if (ctx.match(event, target, src) != .yes) continue;
                const down, _ = titan.scroll.wheel_axes(wheel);
                if (!std.math.isFinite(down) or down == 0) continue;
                if (!titan.scroll.wheel_offset(ctx.metrics, offset, remainder, down, limit)) {
                    if (ctx.wheel_latched(id, wheel.position)) ctx.handle(event, src);
                    continue;
                }
                ctx.latch_wheel(id, wheel.position);
                ctx.handle(event, src);
                moved = true;
            },
            else => {},
        }
    }
    return moved;
}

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
        shell: [app_file.ITEM_ID_BYTES_MAX]u8 = undefined,
        shell_len: u32 = 0,
        /// The `turn/start` of this session that waits for its reply. One at a time: the rows
        /// of `queue` go after it.
        turn_start: ?app_file.PendingTurnStart = null,

        pub fn session(slot: *const Slot) []const u8 {
            return slot.id[0..slot.len];
        }

        /// The row that left with the `turn/start` in flight, `.none` when no row did.
        pub fn in_flight_row(slot: *const Slot) Key {
            const pts = &(slot.turn_start orelse return .none);
            return pts.local_key;
        }
    };
    // The active session always has recovery space in addition to the parked owners.
    const SESSIONS_MAX = 50 + 1;
    /// How many sessions can wait for the reply of a `turn/start` at one time. The other
    /// requests of the client keep the rest of its `ASYNC_SLOTS_MAX`.
    pub const TURN_STARTS_MAX: u32 = 16;
    slots: std.ArrayList(Slot) = .empty,

    pub fn deinit(s: *Sessions, gpa: Allocator) void {
        for (s.slots.items) |*slot| {
            if (slot.turn_start) |*pts| pts.deinit(gpa);
            slot.pending.deinit(gpa);
            slot.queue.deinit(gpa);
        }
        s.slots.deinit(gpa);
    }

    /// The session whose `turn/start` has the request `id`.
    pub fn turn_start_slot(s: *const Sessions, id: i64) ?*Slot {
        for (s.slots.items) |*slot| {
            const pts = &(slot.turn_start orelse continue);
            if (pts.request_id == id) return slot;
        }
        return null;
    }

    pub fn turn_starts(s: *const Sessions) u32 {
        var count: u32 = 0;
        for (s.slots.items) |*slot| count += @intFromBool(slot.turn_start != null);
        return count;
    }

    /// A session with a late `turn/start`: `open` when its own is late, else the first one.
    pub fn late_slot(s: *const Sessions, open: ?[]const u8) ?*Slot {
        var other: ?*Slot = null;
        for (s.slots.items) |*slot| {
            const pts = &(slot.turn_start orelse continue);
            if (!pts.late) continue;
            if (open) |id| if (std.mem.eql(u8, id, slot.session())) return slot;
            if (other == null) other = slot;
        }
        return other;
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
                slot.queue.hold.kind == .none and slot.turn_start == null)
            {
                slot.queue.reset();
                slot.queue.sent = null;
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
    ctx: *titan.Context,
    src: std.lang.SourceLocation,
    label: []const u8,
    tag: []const u8,
) titan.context.Error!bool {
    return keyed_control(ctx, src, .none, label, tag);
}

pub fn keyed_control(
    ctx: *titan.Context,
    src: std.lang.SourceLocation,
    key: titan.id.Key,
    label: []const u8,
    tag: []const u8,
) titan.context.Error!bool {
    return draw_control(ctx, src, key, label, .{ .tag = tag });
}

fn draw_control(
    ctx: *titan.Context,
    src: std.lang.SourceLocation,
    key: titan.id.Key,
    label: []const u8,
    options: struct {
        tag: []const u8,
        icon: titan.command.Icon = .none,
        tip: ?[]const u8 = null,
    },
) titan.context.Error!bool {
    const id = try ctx.make_id(src, key);
    const hit = try titan.element.interact(ctx, src, id, .{});
    const fired = try Button.draw(ctx, src, label, .{
        .tag = options.tag,
        .variant = .icon,
        .size = .default,
        .role = .small,
        .icon = options.icon,
        .interaction = hit,
    });
    if (options.tip) |tip| try titan.Tooltip.new(id).text(tip).side(.above).show(ctx);
    return fired;
}

/// Suppresses duplicate Stop requests for `STOP_WAIT_MS` while an abort is pending.
/// reference: src/gui/app_queue.odin:253 (stop_run), :266 (stop_pending).
pub const StopGuard = struct {
    stopping_ms: u64 = 0,

    pub fn pending(guard: *const StopGuard, busy: bool, now_ms: u64) bool {
        if (guard.stopping_ms == 0 or !busy) return false;
        return now_ms < guard.stopping_ms + STOP_WAIT_MS;
    }

    pub fn wake_deadline(guard: *const StopGuard, busy: bool, now_ms: u64) ?u64 {
        if (!guard.pending(busy, now_ms)) return null;
        return guard.stopping_ms + STOP_WAIT_MS;
    }

    /// Returns whether a Stop request should be sent right now (clearing queue if busy).
    pub const StopDecision = enum(u8) { ignored, abort_only, clear_and_abort };

    pub fn request_stop(guard: *StopGuard, busy: bool, now_ms: u64) StopDecision {
        if (guard.pending(busy, now_ms)) return .ignored;
        if (busy) {
            guard.stopping_ms = @max(now_ms, 1);
            return .clear_and_abort;
        }
        return .abort_only;
    }

    pub fn clear(guard: *StopGuard) void {
        guard.stopping_ms = 0;
    }
};

/// Flattens newlines and carriage returns in a collapsed queue preview.
/// reference: src/gui/app_queue.odin:309 (one_line).
pub fn one_line(buf: []u8, raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var len: usize = 0;
    for (trimmed) |byte| {
        if (byte == '\r') continue;
        if (len >= buf.len) break;
        buf[len] = if (byte == '\n') ' ' else byte;
        len += 1;
    }
    return buf[0..len];
}

/// Computes the left edge of a right-aligned bubble capped at 80% of `tw`.
/// reference: src/gui/app_queue.odin:470 (queue_bubble_x), :476 (bubble_x).
pub fn bubble_x(left: f32, tw: f32, text_width: f32, padx: f32) f32 {
    return left + tw - @min(tw * 0.8, text_width + 2 * padx + 2);
}

/// Rebuilds editor text from a queued row by substituting `[Image #k]` placeholders with
/// corresponding image tokens.
/// reference: src/gui/app_queue.odin:199 (edit_text).
pub fn edit_text(
    gpa: Allocator,
    raw: []const u8,
    image_tokens: []const []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = raw;
    const prefix = "[Image #";
    while (std.mem.find(u8, rest, prefix)) |lo| {
        try out.appendSlice(gpa, rest[0..lo]);
        const after_prefix = rest[lo + prefix.len ..];
        const close = std.mem.findScalar(u8, after_prefix, ']') orelse {
            try out.appendSlice(gpa, rest[lo..]);
            rest = "";
            break;
        };
        const num = std.fmt.parseInt(usize, after_prefix[0..close], 10) catch 0;
        if (num >= 1 and num <= image_tokens.len) {
            try out.appendSlice(gpa, image_tokens[num - 1]);
        } else {
            try out.appendSlice(gpa, rest[lo .. lo + prefix.len + close + 1]);
        }
        rest = after_prefix[close + 1 ..];
    }
    try out.appendSlice(gpa, rest);
    return out.toOwnedSlice(gpa);
}

/// Prepends `/skill:<name> ` to a draft while preserving the relative caret position.
/// reference: src/gui/app_queue.odin:298 (insert_skill).
pub fn insert_skill_prefix(
    buf: []u8,
    draft: []const u8,
    caret: usize,
    skill_name: []const u8,
) struct { text: []const u8, caret: usize } {
    var prefix_buf: [128]u8 = undefined;
    const prefix = std.mem.print(&prefix_buf, "/skill:{s} ", .{skill_name}) catch return .{
        .text = draft,
        .caret = @min(caret, draft.len),
    };
    if (prefix.len + draft.len > buf.len) {
        return .{ .text = draft, .caret = @min(caret, draft.len) };
    }
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len .. prefix.len + draft.len], draft);
    return .{
        .text = buf[0 .. prefix.len + draft.len],
        .caret = @min(caret, draft.len) + prefix.len,
    };
}

/// Decides whether injecting a skill uses the silent RPC command or falls back to inserting
/// `/skill:<name> ` into the composer.
/// reference: src/gui/app_queue.odin:882 (inject_skill).
pub const SkillInjectAction = enum(u8) { inject_rpc, insert_fallback };

pub fn inject_skill_plan(ext_ok: bool, skill_path: []const u8) SkillInjectAction {
    if (!ext_ok or skill_path.len == 0) return .insert_fallback;
    return .inject_rpc;
}

/// Decides actions when removing a skill from context: disable project auto-load if active and
/// notify the agent when extensions are supported.
/// reference: src/gui/app_queue.odin:904 (remove_skill).
pub const SkillRemovePlan = struct {
    disable_auto_load: bool,
    send_remove_rpc: bool,
};

pub fn remove_skill_plan(in_project_auto: bool, ext_ok: bool) SkillRemovePlan {
    return .{
        .disable_auto_load = in_project_auto,
        .send_remove_rpc = ext_ok,
    };
}

/// Applies an agent `set_editor_text` event: replaces the edit stash if currently editing a
/// queued row, otherwise replaces the composer text and moves the caret to the end.
/// reference: src/gui/app_queue.odin:920 (consume_editor_text).
pub fn consume_editor_text(
    editing: bool,
    composer_buf: []u8,
    composer_len: *u32,
    composer_caret: *u32,
    stash_buf: []u8,
    stash_len: *u32,
    incoming: []const u8,
) void {
    if (editing) {
        const n = @min(incoming.len, stash_buf.len);
        @memcpy(stash_buf[0..n], incoming[0..n]);
        stash_len.* = @intCast(n);
        return;
    }
    const n = @min(incoming.len, composer_buf.len);
    @memcpy(composer_buf[0..n], incoming[0..n]);
    composer_len.* = @intCast(n);
    composer_caret.* = @intCast(n);
}

const testing = std.testing;

// reference: src/gui/app_queue.odin:106
test "queue: pull_begin, steer_pulled preserve image counts and pull_clear resets snapshot" {
    const gpa = testing.allocator;
    var q: Queue = .{};
    defer q.deinit(gpa);
    const steers = [_][]const u8{ "first steer", "second steer" };
    const imgs = [_]u8{ 2, 1 };
    try q.pull_begin(gpa, &steers, &imgs, 1);
    try testing.expectEqual(@as(u32, 2), q.pull_count);

    const withdrawn = [_][]const u8{ "second steer", "extra follow-up" };
    const res = try q.steer_pulled(gpa, &withdrawn);
    try testing.expectEqual(@as(u32, 0), q.pull_count);
    try testing.expectEqual(@as(u32, 1), res.inserted);
    try testing.expect(res.edit_key != null);
    const idx = q.find(res.edit_key.?).?;
    try testing.expectEqualStrings("second steer", q.text(idx));
    try testing.expectEqual(@as(u8, 1), q.image_counts[idx]);
}

// reference: src/gui/app_queue.odin:199
test "queue: edit_text rebuilds image tokens and one_line flattens line breaks" {
    const gpa = testing.allocator;
    const tokens = [_][]const u8{ "<IMG1>", "<IMG2>" };
    const rebuilt = try edit_text(gpa, "See [Image #1] and [Image #2]!", &tokens);
    defer gpa.free(rebuilt);
    try testing.expectEqualStrings("See <IMG1> and <IMG2>!", rebuilt);

    var line_buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "hello world",
        one_line(&line_buf, "  hello\r\nworld \n"),
    );
    try testing.expectApproxEqAbs(@as(f32, 400), bubble_x(100, 500, 174, 12), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 200), bubble_x(100, 500, 600, 12), 0.01);
}

// reference: src/gui/app_queue.odin:253
test "queue: stop_run and stop_pending suppress duplicate Stop for 5 seconds" {
    var guard: StopGuard = .{};
    try testing.expect(!guard.pending(true, 100));
    try testing.expectEqual(.clear_and_abort, guard.request_stop(true, 100));
    try testing.expect(guard.pending(true, 1000));
    try testing.expectEqual(.ignored, guard.request_stop(true, 1000));
    try testing.expectEqual(@as(?u64, 5100), guard.wake_deadline(true, 1000));
    try testing.expect(!guard.pending(true, 5100));
    try testing.expectEqual(.clear_and_abort, guard.request_stop(true, 5100));
    try testing.expectEqual(.abort_only, guard.request_stop(false, 5200));
}

// reference: src/gui/app_queue.odin:298
test "queue: insert_skill_prefix, inject/remove plans, and consume_editor_text" {
    var buf: [128]u8 = undefined;
    const ins = insert_skill_prefix(&buf, "fix tests", 4, "zig-lang");
    try testing.expectEqualStrings("/skill:zig-lang fix tests", ins.text);
    try testing.expectEqual(@as(usize, "/skill:zig-lang ".len + 4), ins.caret);

    try testing.expectEqual(SkillInjectAction.insert_fallback, inject_skill_plan(false, "/a/b"));
    try testing.expectEqual(SkillInjectAction.insert_fallback, inject_skill_plan(true, ""));
    try testing.expectEqual(SkillInjectAction.inject_rpc, inject_skill_plan(true, "/a/SKILL.md"));

    const rem = remove_skill_plan(true, true);
    try testing.expect(rem.disable_auto_load and rem.send_remove_rpc);

    var comp: [64]u8 = undefined;
    var stash: [64]u8 = undefined;
    var comp_len: u32 = 0;
    var caret: u32 = 0;
    var stash_len: u32 = 0;
    consume_editor_text(false, &comp, &comp_len, &caret, &stash, &stash_len, "agent text");
    try testing.expectEqualStrings("agent text", comp[0..comp_len]);
    try testing.expectEqual(@as(u32, 10), caret);

    consume_editor_text(true, &comp, &comp_len, &caret, &stash, &stash_len, "stashed text");
    try testing.expectEqualStrings("agent text", comp[0..comp_len]);
    try testing.expectEqualStrings("stashed text", stash[0..stash_len]);
}
