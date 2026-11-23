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

const TITLE_BYTES_MAX = @import("app.zig").TITLE_BYTES_MAX;
const DISPLAY_BYTES_MAX = 96;
const PLAN_LABEL_BYTES_MAX = "P step ".len + 2 * 19; // Two positive i64 values.

const Identity = struct {
    display: [DISPLAY_BYTES_MAX]u8 = undefined,
    display_len: u8 = 0,
    name: [TITLE_BYTES_MAX]u8 = undefined,
    name_len: ?u16 = null,
};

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

    fn from(id: []const u8) Error!RunId {
        if (id.len == 0 or id.len > ID_MAX) return error.InvalidWorker;
        var result: RunId = .{ .len = @intCast(id.len) };
        @memcpy(result.bytes[0..id.len], id);
        return result;
    }

    pub fn get(id: *const RunId) []const u8 {
        return id.bytes[0..id.len];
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
    ids: [WORKERS_MAX][ID_MAX]u8 = undefined,
    lengths: [WORKERS_MAX]u8 = undefined,
    view_keys: [WORKERS_MAX]u64 = undefined,
    states: [WORKERS_MAX]State = undefined,
    identities: [WORKERS_MAX]Identity = undefined,
    plan_labels: [WORKERS_MAX][PLAN_LABEL_BYTES_MAX]u8 = undefined,
    plan_lengths: [WORKERS_MAX]u8 = undefined,
    count: u16 = 0,
    opened: [WORKERS_MAX]Worker = undefined,
    pinned: [WORKERS_MAX]bool = undefined,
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
            self.count += 1;
            break :add @as(Worker, @fromBackingInt(i));
        };
        const i = @backingInt(worker);
        self.states[i] = next;
        const plan = data.plan orelse 0;
        const step = data.step orelse 0;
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
                next.identities[i] = self.identities[@backingInt(old)];
            }
        }
        for (0..self.open_count) |i| {
            const worker = next.find(self.session_id(self.index_at(@intCast(i)))) orelse continue;
            next.opened[next.open_count] = worker;
            next.pinned[next.open_count] = self.pinned[i];
            if (self.active == @as(u32, @intCast(i))) next.active = next.open_count;
            next.open_count += 1;
        }
        self.* = next;
        return partial;
    }

    pub fn restore(self: *Tabs, id: []const u8, pinned: bool) void {
        const worker = self.find(id) orelse return;
        for (self.opened[0..self.open_count]) |opened| if (opened == worker) return;
        self.opened[self.open_count] = worker;
        self.pinned[self.open_count] = pinned;
        self.open_count += 1;
    }

    pub fn open(self: *Tabs, index: u32) void {
        if (index >= self.count) return;
        const worker: Worker = @fromBackingInt(@intCast(index));
        var preview: ?u16 = null;
        for (0..self.open_count) |i| {
            if (self.opened[i] == worker) {
                self.active = @intCast(i);
                return;
            }
            if (!self.pinned[i]) preview = @intCast(i);
        }
        const tab = preview orelse self.open_count;
        if (preview == null) self.open_count += 1;
        self.opened[tab] = worker;
        self.pinned[tab] = false;
        self.active = tab;
    }

    pub fn toggle_pin(self: *Tabs, tab: u32) void {
        if (tab >= self.open_count) return;
        self.pinned[tab] = !self.pinned[tab];
        if (self.pinned[tab]) return;
        for (0..self.open_count) |i| {
            if (i == tab or self.pinned[i]) continue;
            self.close(@intCast(i));
            const shifted = tab - @intFromBool(i < tab);
            self.move(shifted, self.open_count - 1);
            return;
        }
        self.move(tab, self.open_count - 1);
    }

    /// Convert an insertion slot into a final index. A tab cannot cross the pin boundary.
    pub fn destination(self: *const Tabs, from: u32, slot: u32) u32 {
        std.debug.assert(from < self.open_count);
        std.debug.assert(slot <= self.open_count);
        // All pinned tabs come first. At most one preview follows them.
        if (!self.pinned[from]) return from;
        const last = self.open_count - 1;
        return @min(slot -| @intFromBool(from < slot), last - @intFromBool(!self.pinned[last]));
    }

    pub fn move(self: *Tabs, from: u32, to: u32) void {
        if (from == to) return;
        std.debug.assert(to < self.open_count);
        // Pin changes can move the sole preview to the end of the strip.
        const worker = self.opened[from];
        const pin = self.pinned[from];
        if (from < to) {
            @memmove(self.opened[from..to], self.opened[from + 1 .. to + 1]);
            @memmove(self.pinned[from..to], self.pinned[from + 1 .. to + 1]);
        } else {
            @memmove(self.opened[to + 1 .. from + 1], self.opened[to..from]);
            @memmove(self.pinned[to + 1 .. from + 1], self.pinned[to..from]);
        }
        self.opened[to] = worker;
        self.pinned[to] = pin;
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
        @memmove(self.pinned[tab..end], self.pinned[tab + 1 .. end + 1]);
        if (self.active) |active| {
            if (active == tab) self.active = null;
            if (active > tab) self.active = active - 1;
        }
    }
};
