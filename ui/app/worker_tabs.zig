//! Workers belong to the open root session. Only opened workers occupy the strip.
const std = @import("std");
const client = @import("ymir_client");
const wire = client.wire;
const ID_MAX = client.client.SESSION_ID_BYTES_MAX;
pub const WORKERS_MAX = 256;
comptime {
    std.debug.assert(ID_MAX <= std.math.maxInt(u8));
}
const Worker = enum(u16) { _ };
pub const State = enum(u8) {
    queued,
    running,
    sleeping,
    done,
    failed,
    cancelled,
    died,

    // A failed row does not say whether the scheduler recorded an end for that run.
    pub fn known_end(state: State) bool {
        return switch (state) {
            .done, .cancelled, .died => true,
            .queued, .running, .sleeping, .failed => false,
        };
    }

    pub fn caption(state: State) []const u8 {
        return switch (state) {
            .queued => "Queued",
            .running => "Running",
            .sleeping => "Waiting",
            .done => "Done",
            .failed => "Failed",
            .cancelled => "Cancelled",
            .died => "Died",
        };
    }

    pub fn color(state: State) @import("ymui").command.ColorToken {
        return switch (state) {
            .running => .success,
            .done => .accent,
            .failed, .died => .danger,
            .queued, .sleeping, .cancelled => .faint,
        };
    }
};
pub const Error = error{ TooManyWorkers, InvalidWorker };

/// How far the read of a worker's own timeline came.
pub const Load = enum { loading, ready, failed, missing };

const QUEUED_NOTE = "Queued: at most {d} workers run at once; it starts when one of them ends";
pub const EMPTY_TEXT_BYTES_MAX = QUEUED_NOTE.len + 16;

/// Why the timeline of the worker on screen has no rows; `state` null: no worker is on screen.
/// The texts are src/i18n/i18n.odin:800-909 (EN). The wire does not give the held slots
/// (held_session, held_extra, held_max): a queued worker names the `workers_max` setting.
// reference: src/gui/app_workers.odin:339 (worker_empty_text)
pub fn empty_text(
    buffer: *[EMPTY_TEXT_BYTES_MAX]u8,
    state: ?State,
    load: Load,
    workers_max: i32,
) []const u8 {
    const worker = state orelse return "Transcript unavailable";
    if (worker == .queued) return std.mem.print(buffer, QUEUED_NOTE, .{workers_max}) catch
        unreachable;
    return switch (load) {
        .loading => "Loading…",
        .missing => switch (worker) {
            .running, .sleeping => "Starting… its transcript shows once it writes",
            .queued, .done, .failed, .cancelled, .died => "Transcript file not found",
        },
        .failed => "Transcript could not be read",
        .ready => "(empty)",
    };
}

const TITLE_BYTES_MAX = @import("app.zig").TITLE_BYTES_MAX;
const DISPLAY_BYTES_MAX = 96;
/// The host's limit of `display_description` (server/src/workers/tools.zig: "≤320 bytes").
const DESCRIPTION_BYTES_MAX = 320;
const PLAN_LABEL_BYTES_MAX = "P step ".len + 2 * 19; // Two positive i64 values.

const Identity = struct {
    display: [DISPLAY_BYTES_MAX]u8 = undefined,
    display_len: u8 = 0,
    name: [TITLE_BYTES_MAX]u8 = undefined,
    name_len: ?u16 = null,
    description: [DESCRIPTION_BYTES_MAX]u8 = undefined,
    description_len: u16 = 0,
};

/// The worker's `display_description` of its state value, cut to its limit at a codepoint;
/// "" for none. Its line breaks stay: the card puts them on one line.
fn description_text(value: wire.Value) []const u8 {
    if (value != .object) return "";
    const field = value.object.get("display_description") orelse return "";
    if (field != .string or !std.unicode.utf8ValidateSlice(field.string)) return "";
    return @import("markdown.zig").clip_utf8(field.string, DESCRIPTION_BYTES_MAX);
}

fn display_text(value: wire.Value) []const u8 {
    if (value != .object) return "";
    const field = value.object.get("display_title") orelse return "";
    if (field != .string or field.string.len > DISPLAY_BYTES_MAX) return "";
    const view = std.unicode.Utf8View.init(field.string) catch return "";
    var it = view.iterator();
    while (it.nextCodepoint()) |r| switch (r) {
        0...0x1f,
        0x7f...0x9f,
        0x61c,
        0x200e...0x200f,
        0x2028...0x202e,
        0x2066...0x2069,
        => return "",
        else => {},
    };
    return field.string;
}
pub const RunId = struct {
    bytes: [ID_MAX]u8 = undefined,
    len: u8,

    pub fn from(id: []const u8) Error!RunId {
        if (id.len == 0 or id.len > ID_MAX) return error.InvalidWorker;
        var result: RunId = .{ .len = @intCast(id.len) };
        @memcpy(result.bytes[0..id.len], id);
        return result;
    }

    pub fn get(id: *const RunId) []const u8 {
        return id.bytes[0..id.len];
    }
};

/// UI state for one owner, keyed by run ID, not by a roster slot.
pub const Dismissals = struct {
    const Phase = enum { held, ended, reopen, closed };
    const Entry = struct { id: RunId, phase: Phase };
    const entries_max = 2 * WORKERS_MAX;
    entries: std.MultiArrayList(Entry) = .empty,

    pub const ReserveError = std.mem.Allocator.Error || error{TooManyWorkers};

    pub fn reserve(list: *Dismissals, gpa: std.mem.Allocator, count: u32) ReserveError!void {
        if (list.entries.len + count > entries_max) return error.TooManyWorkers;
        try list.entries.ensureUnusedCapacity(gpa, count);
    }

    pub fn deinit(list: *Dismissals, gpa: std.mem.Allocator) void {
        list.entries.deinit(gpa);
    }

    fn find(list: *const Dismissals, id: []const u8) ?usize {
        for (list.entries.items(.id), 0..) |*entry, i| {
            if (std.mem.eql(u8, id, entry.get())) return i;
        }
        return null;
    }

    pub fn hidden(list: *const Dismissals, id: []const u8) bool {
        const i = list.find(id) orelse return false;
        return switch (list.entries.items(.phase)[i]) {
            .held, .ended => true,
            .reopen, .closed => false,
        };
    }

    pub fn blocks_tab(list: *const Dismissals, id: []const u8) bool {
        const i = list.find(id) orelse return false;
        return list.entries.items(.phase)[i] != .reopen;
    }

    pub fn close_tab(list: *Dismissals, id: []const u8) void {
        list.set(id, .closed);
    }

    pub fn hide(list: *Dismissals, id: []const u8, state: State) void {
        list.set(id, if (state.known_end()) .ended else .held);
    }

    fn set(list: *Dismissals, id: []const u8, phase: Phase) void {
        if (list.find(id)) |i| {
            list.entries.items(.phase)[i] = phase;
        } else {
            list.entries.appendAssumeCapacity(.{
                .id = RunId.from(id) catch unreachable,
                .phase = phase,
            });
        }
    }

    pub fn show(list: *Dismissals, id: []const u8) void {
        if (list.find(id)) |i| list.entries.swapRemove(i);
    }

    /// A held dismissal survives both an ambiguous failure and a missing row.
    fn observe(phase: *Phase, state: State) void {
        if (phase.* == .closed) return;
        if (state.known_end()) {
            phase.* = .ended;
        } else if (state == .running and phase.* == .ended) {
            phase.* = .reopen;
        }
    }

    pub fn update(list: *Dismissals, tabs: *Tabs, worker: Worker) void {
        const index = @backingInt(worker);
        const id = tabs.session_id(index);
        const i = list.find(id) orelse return;
        const phase = &list.entries.items(.phase)[i];
        observe(phase, tabs.states[index]);
        if (phase.* != .reopen) return;
        tabs.reopen(worker);
        list.entries.swapRemove(i);
    }

    pub fn load(list: *Dismissals, tabs: *Tabs, complete: bool) void {
        var i = list.entries.len;
        while (i > 0) {
            i -= 1;
            const id = list.entries.items(.id)[i].get();
            if (tabs.find(id)) |worker| {
                list.update(tabs, worker);
            } else if (complete and list.entries.items(.phase)[i] != .held) {
                list.entries.swapRemove(i);
            }
        }
    }

    pub fn load_background(list: *Dismissals, rows: *const Background, range: Range) void {
        var i = list.entries.len;
        while (i > 0) {
            i -= 1;
            const id = list.entries.items(.id)[i].get();
            const phase = &list.entries.items(.phase)[i];
            const end = range.start + range.count;
            for (rows.ids[range.start..end], rows.states[range.start..end]) |*row, state| {
                if (!std.mem.eql(u8, row.get(), id)) continue;
                observe(phase, state);
                break;
            } else if (phase.* != .held) {
                list.entries.swapRemove(i);
            }
        }
    }
};

pub const Range = struct { start: u32 = 0, count: u32 = 0 };

/// One page of sidebar rosters. Only the open owner has tabs and a live subscription.
/// Resolve a background run again after opening the owner: a list index is not an identity.
pub const Background = struct {
    pub const OWNERS_MAX = @import("sidebar.zig").PROJECT_ROWS;
    owners: [OWNERS_MAX]RunId = undefined,
    ranges: [OWNERS_MAX]Range = undefined,
    owner_count: u32 = 0,
    ids: [WORKERS_MAX]RunId = undefined,
    states: [WORKERS_MAX]State = undefined,
    count: u32 = 0,

    pub fn range(self: *const Background, owner: []const u8) Range {
        for (self.owners[0..self.owner_count], self.ranges[0..self.owner_count]) |*id, rows| {
            if (std.mem.eql(u8, owner, id.get())) return rows;
        }
        return .{};
    }

    pub fn append(self: *Background, owner: []const u8, list: []const wire.WorkerInfo) Error!void {
        if (list.len == 0) return;
        if (self.owner_count == OWNERS_MAX or list.len > WORKERS_MAX - self.count) {
            return error.TooManyWorkers;
        }
        const start = self.count;
        const owner_id = try RunId.from(owner);
        errdefer self.count = start;
        for (list) |entry| {
            const state = std.meta.stringToEnum(State, entry.state) orelse
                return error.InvalidWorker;
            self.ids[self.count] = try RunId.from(entry.session);
            self.states[self.count] = state;
            self.count += 1;
        }
        self.owners[self.owner_count] = owner_id;
        self.ranges[self.owner_count] = .{ .start = start, .count = self.count - start };
        self.owner_count += 1;
    }
};

pub const Tabs = struct {
    const Kind = enum { pinned, automatic, preview };

    ids: [WORKERS_MAX][ID_MAX]u8 = undefined,
    lengths: [WORKERS_MAX]u8 = undefined,
    view_keys: [WORKERS_MAX]u64 = undefined,
    states: [WORKERS_MAX]State = undefined,
    cleanup_at: [WORKERS_MAX]?u64 = undefined,
    identities: [WORKERS_MAX]Identity = undefined,
    plan_labels: [WORKERS_MAX][PLAN_LABEL_BYTES_MAX]u8 = undefined,
    plan_lengths: [WORKERS_MAX]u8 = undefined,
    plans: [WORKERS_MAX]i64 = @splat(0),
    plan_steps: [WORKERS_MAX]i64 = @splat(0),
    own_plans: [WORKERS_MAX]i64 = @splat(0),
    plan_picks: [WORKERS_MAX]i64 = @splat(0),
    plan_popups: [WORKERS_MAX]bool = @splat(false),
    count: u16 = 0,
    opened: [WORKERS_MAX]Worker = undefined,
    kinds: [WORKERS_MAX]Kind = undefined,
    open_count: u16 = 0,
    active: ?u32 = null,

    pub fn session_id(self: *const Tabs, index: u32) []const u8 {
        std.debug.assert(index < self.count);
        return self.ids[index][0..self.lengths[index]];
    }

    pub fn index_at(self: *const Tabs, tab: u32) u32 {
        std.debug.assert(tab < self.open_count);
        return @backingInt(self.opened[tab]);
    }

    pub fn status(self: *const Tabs, index: u32) []const u8 {
        return switch (self.states[index]) {
            .queued => "Queued",
            .running => "Running",
            .sleeping => "Waiting",
            .done => "Done",
            .failed => "Failed",
            .cancelled => "Cancelled",
            .died => "Died",
        };
    }

    pub fn icon_color(self: *const Tabs, tab: u32) @import("ymui").command.ColorToken {
        return self.states[self.index_at(tab)].color();
    }

    pub fn set_name(self: *Tabs, worker: Worker, title: []const u8) void {
        const identity = &self.identities[@backingInt(worker)];
        const kept = @import("markdown.zig").clip_utf8(title, identity.name.len);
        @memcpy(identity.name[0..kept.len], kept);
        identity.name_len = @intCast(kept.len);
    }

    pub fn set_display(self: *Tabs, worker: Worker, value: wire.Value) void {
        const identity = &self.identities[@backingInt(worker)];
        const title = display_text(value);
        @memcpy(identity.display[0..title.len], title);
        identity.display_len = @intCast(title.len);
        const objective = description_text(value);
        @memcpy(identity.description[0..objective.len], objective);
        identity.description_len = @intCast(objective.len);
    }

    /// The worker's display description; "" for none.
    pub fn description(self: *const Tabs, index: u32) []const u8 {
        std.debug.assert(index < self.count);
        const identity = &self.identities[index];
        return identity.description[0..identity.description_len];
    }

    pub fn find(self: *const Tabs, id: []const u8) ?Worker {
        for (0..self.count) |i| {
            if (std.mem.eql(u8, self.session_id(@intCast(i)), id)) {
                return @fromBackingInt(@intCast(i));
            }
        }
        return null;
    }

    pub fn update(self: *Tabs, data: wire.WorkerInfo) Error!void {
        const next = std.meta.stringToEnum(State, data.state) orelse return error.InvalidWorker;
        if (data.session.len == 0 or data.session.len > ID_MAX) return error.InvalidWorker;
        const worker = self.find(data.session) orelse add: {
            if (self.count == WORKERS_MAX) return error.TooManyWorkers;
            const i = self.count;
            @memcpy(self.ids[i][0..data.session.len], data.session);
            self.lengths[i] = @intCast(data.session.len);
            self.view_keys[i] = std.hash.Wyhash.hash(0, data.session);
            self.identities[i] = .{};
            self.cleanup_at[i] = null;
            self.plans[i] = 0;
            self.plan_steps[i] = 0;
            self.own_plans[i] = 0;
            self.plan_picks[i] = 0;
            self.plan_popups[i] = false;
            self.states[i] = next;
            self.count += 1;
            break :add @as(Worker, @fromBackingInt(i));
        };
        const i = @backingInt(worker);
        if (self.states[i] != next) self.cleanup_at[i] = null;
        self.states[i] = next;
        const plan = data.plan orelse 0;
        const step = data.step orelse 0;
        self.plans[i] = plan;
        self.plan_steps[i] = step;
        const label = if (plan > 0 and step > 0)
            std.mem.print(&self.plan_labels[i], "P{d} step {d}", .{ plan, step }) catch unreachable
        else
            "";
        self.plan_lengths[i] = @intCast(label.len);
    }

    /// Rebuild by session id, not snapshot order. An absent worker loses its tab.
    pub fn load(self: *Tabs, list: []const wire.WorkerInfo) bool {
        var next: Tabs = .{};
        // workers/list is in start order. Keep the newest workers when history is long.
        const start = list.len -| WORKERS_MAX;
        var partial = start != 0;
        for (list[start..]) |entry| {
            next.update(entry) catch {
                partial = true;
                continue;
            };
            if (self.find(entry.session)) |old| {
                const i = @backingInt(next.find(entry.session).?);
                const previous = @backingInt(old);
                next.identities[i] = self.identities[previous];
                next.own_plans[i] = self.own_plans[previous];
                next.plan_picks[i] = self.plan_picks[previous];
                next.plan_popups[i] = self.plan_popups[previous];
                if (next.states[i] == self.states[previous]) {
                    next.cleanup_at[i] = self.cleanup_at[previous];
                }
            }
        }
        for (0..self.open_count) |i| {
            const worker = next.find(self.session_id(self.index_at(@intCast(i)))) orelse continue;
            next.opened[next.open_count] = worker;
            next.kinds[next.open_count] = self.kinds[i];
            if (self.active == @as(u32, @intCast(i))) next.active = next.open_count;
            next.open_count += 1;
        }
        self.* = next;
        return partial;
    }

    pub fn restore(self: *Tabs, id: []const u8, pinned: bool) void {
        const worker = self.find(id) orelse return;
        for (self.opened[0..self.open_count]) |opened| if (opened == worker) return;
        if (pinned) return self.add_tab(worker, .pinned);
        if (self.states[@backingInt(worker)] == .running) {
            return self.add_tab(worker, .automatic);
        }
        // The saved order records only the pin bit. Only its last unpinned tab is a preview.
        if (self.preview_tab()) |tab| self.kinds[tab] = .automatic;
        self.add_tab(worker, .preview);
    }

    pub fn adopt(self: *Tabs, list: *const Dismissals, index: u32) void {
        std.debug.assert(index < self.count);
        if (self.states[index] != .running) return;
        if (list.blocks_tab(self.session_id(index))) return;
        self.reopen(@fromBackingInt(@as(u16, @intCast(index))));
    }

    fn reopen(self: *Tabs, worker: Worker) void {
        for (self.opened[0..self.open_count]) |opened| {
            if (opened == worker) return;
        }
        self.add_tab(worker, .automatic);
    }

    fn preview_tab(self: *const Tabs) ?u32 {
        if (self.open_count == 0) return null;
        const last = self.open_count - 1;
        return if (self.kinds[last] == .preview) last else null;
    }

    fn add_tab(self: *Tabs, worker: Worker, kind: Kind) void {
        std.debug.assert(self.open_count < self.count);
        const last = self.open_count;
        const preview = self.preview_tab();
        self.opened[last] = worker;
        self.kinds[last] = kind;
        self.open_count += 1;
        // A background tab does not replace the preview or take its selection.
        if (preview) |tab| self.move(last, tab);
    }

    pub fn is_pinned(self: *const Tabs, tab: u32) bool {
        return tab < self.open_count and self.kinds[tab] == .pinned;
    }

    pub fn open(self: *Tabs, index: u32) void {
        if (index >= self.count) return;
        const worker: Worker = @fromBackingInt(@intCast(index));
        for (0..self.open_count) |i| {
            if (self.opened[i] == worker) {
                self.active = @intCast(i);
                return;
            }
        }
        const preview = self.preview_tab();
        const tab = preview orelse self.open_count;
        if (preview == null) self.open_count += 1;
        self.opened[tab] = worker;
        self.kinds[tab] = .preview;
        self.active = tab;
    }

    pub fn toggle_pin(self: *Tabs, tab: u32) void {
        if (tab >= self.open_count) return;
        if (self.kinds[tab] != .pinned) {
            self.kinds[tab] = .pinned;
            return;
        }
        if (self.preview_tab()) |preview| self.close(preview);
        self.kinds[tab] = .preview;
        self.move(tab, self.open_count - 1);
    }

    /// Convert an insertion slot into a final index. A tab cannot cross the pin boundary.
    pub fn destination(self: *const Tabs, from: u32, slot: u32) u32 {
        std.debug.assert(from < self.open_count);
        std.debug.assert(slot <= self.open_count);
        // Permanent tabs can move within their group. The preview stays last.
        const preview = self.preview_tab();
        if (preview == from) return from;
        const last = self.open_count - 1 - @intFromBool(preview != null);
        return @min(slot -| @intFromBool(from < slot), last);
    }

    pub fn move(self: *Tabs, from: u32, to: u32) void {
        if (from == to) return;
        std.debug.assert(to < self.open_count);
        // Pin changes can move the sole preview to the end of the strip.
        const worker = self.opened[from];
        const kind = self.kinds[from];
        if (from < to) {
            @memmove(self.opened[from..to], self.opened[from + 1 .. to + 1]);
            @memmove(self.kinds[from..to], self.kinds[from + 1 .. to + 1]);
        } else {
            @memmove(self.opened[to + 1 .. from + 1], self.opened[to..from]);
            @memmove(self.kinds[to + 1 .. from + 1], self.kinds[to..from]);
        }
        self.opened[to] = worker;
        self.kinds[to] = kind;
        if (self.active) |active| {
            if (active == from) self.active = to else if (active > from and active <= to)
                self.active = active - 1
            else if (active >= to and active < from) self.active = active + 1;
        }
    }

    pub fn close(self: *Tabs, tab: u32) void {
        if (tab >= self.open_count) return;
        self.open_count -= 1;
        const end = self.open_count;
        @memmove(self.opened[tab..end], self.opened[tab + 1 .. end + 1]);
        @memmove(self.kinds[tab..end], self.kinds[tab + 1 .. end + 1]);
        if (self.active) |active| {
            if (active == tab) self.active = null;
            if (active > tab) self.active = active - 1;
        }
    }
};
