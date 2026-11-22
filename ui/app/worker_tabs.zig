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
const State = enum { queued, running, sleeping, done, failed, cancelled, died };
pub const Error = error{ TooManyWorkers, InvalidWorker };

pub const Tabs = struct {
    ids: [WORKERS_MAX][ID_MAX]u8 = undefined,
    lengths: [WORKERS_MAX]u8 = undefined,
    view_keys: [WORKERS_MAX]u64 = undefined,
    states: [WORKERS_MAX]State = undefined,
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
        return switch (self.states[self.index_at(tab)]) {
            .running => .success,
            .done => .accent,
            .failed, .died => .danger,
            .queued, .sleeping, .cancelled => .faint,
        };
    }

    fn find(self: *const Tabs, id: []const u8) ?Worker {
        for (0..self.count) |i| {
            if (std.mem.eql(u8, self.session_id(@intCast(i)), id)) return @fromBackingInt(@intCast(i));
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
            self.count += 1;
            break :add @as(Worker, @fromBackingInt(i));
        };
        self.states[@backingInt(worker)] = next;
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
            };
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
            return;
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
