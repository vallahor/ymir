//! Inclusive build time by call site. Disabled zones do not read the clock.
const std = @import("std");
const ids = @import("id.zig");
const Source = std.lang.SourceLocation;

pub const SITES_MAX = 64;
pub const Sample = struct {
    source: Source,
    calls: u32,
    ns: u64,
};

pub const Start = struct {
    site: ids.Id,
    source: Source,
    time: std.Io.Timestamp,
};

pub fn begin(io: ?std.Io, comptime src: Source) ?Start {
    const clock = io orelse return null;
    const site = comptime ids.make(.none, src, .{ .text = src.module });
    return .{ .site = site, .source = src, .time = .now(clock, .awake) };
}

pub const Table = struct {
    sites: [SITES_MAX]ids.Id = undefined,
    samples: [SITES_MAX]Sample = undefined,
    len: u32 = 0,
    dropped: u32 = 0,

    pub fn rows(table: *const Table) []const Sample {
        return table.samples[0..table.len];
    }

    pub fn end(table: *Table, io: ?std.Io, start: ?Start) void {
        const mark = start orelse return;
        const elapsed = mark.time.untilNow(io.?, .awake).toNanoseconds();
        const ns: u64 = @intCast(std.math.clamp(elapsed, 0, std.math.maxInt(u64)));
        for (table.sites[0..table.len], 0..) |site, i| {
            if (mark.site != site) continue;
            table.samples[i].calls +|= 1;
            table.samples[i].ns +|= ns;
            return;
        }
        if (table.len == SITES_MAX) {
            table.dropped +|= 1;
            return;
        }
        table.sites[table.len] = mark.site;
        table.samples[table.len] = .{ .source = mark.source, .calls = 1, .ns = ns };
        table.len += 1;
    }
};
